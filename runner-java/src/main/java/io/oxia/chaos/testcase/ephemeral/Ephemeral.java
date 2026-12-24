/*
 * Copyright © 2026 The Oxia Authors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package io.oxia.chaos.testcase.ephemeral;

import static io.oxia.chaos.util.Timing.addSaturated;
import static io.oxia.chaos.util.Timing.elapsedMillis;
import static io.oxia.chaos.util.Timing.elapsedSeconds;

import dev.failsafe.Failsafe;
import dev.failsafe.RetryPolicy;
import dev.failsafe.Timeout;
import io.oxia.chaos.cmd.Options;
import io.oxia.chaos.error.ViolationException;
import io.oxia.chaos.obser.Metrics;
import io.oxia.chaos.obser.Telemetry;
import io.oxia.chaos.ops.Checkpoint;
import io.oxia.chaos.ops.Operation;
import io.oxia.chaos.testcase.CaseContext;
import io.oxia.chaos.testcase.TestCase;
import io.oxia.chaos.testcase.ephemeral.Owner.OwnedValue;
import io.oxia.chaos.testcase.ephemeral.Owner.OwnedVersion;
import io.oxia.chaos.testcase.ephemeral.Owner.OwnerOperationException;
import io.oxia.chaos.testcase.ephemeral.Owner.OwnerUnavailableException;
import io.oxia.chaos.util.RatePacer;
import io.oxia.chaos.util.RetryUtils;
import io.oxia.chaos.util.SummaryUtils;
import io.oxia.chaos.util.ValueGenerator;
import io.oxia.client.api.CloseableIterable;
import io.oxia.client.api.GetResult;
import io.oxia.client.api.SyncOxiaClient;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Objects;
import java.util.Optional;
import java.util.SplittableRandom;
import java.util.concurrent.ConcurrentSkipListMap;
import java.util.function.Supplier;
import lombok.extern.slf4j.Slf4j;

/**
 * Checks that ephemeral records live exactly as long as the session that owns them.
 *
 * <p>Two owner child processes each hold a slice of ephemeral keys while an observer client in this
 * process verifies them. Owners are ended in turn, either gracefully or by SIGKILL, so Oxia must
 * delete their records on close or expire them on the session timeout, but never earlier.
 */
@Slf4j
public final class Ephemeral implements TestCase {

  private static final List<String> SLOT_NAMES = List.of("a", "b");
  private static final Duration INITIAL_RETRY_DELAY = Duration.ofMillis(100);
  private static final Duration MAX_RETRY_DELAY = Duration.ofSeconds(5);
  private static final Duration OBSERVER_ATTEMPT_TIMEOUT = Duration.ofSeconds(10);
  private static final Duration DRAIN_POLL_INTERVAL = Duration.ofSeconds(1);

  /**
   * Whether a crashed owner's records are checked against the lower bound of the session timeout.
   * The bound needs the owner's heartbeats to have kept succeeding, which the case can only infer
   * from its own requests: a network fault on the heartbeats' path alone stops them unseen, and the
   * server then rightly expires the session early. Scenarios that inject such faults turn the check
   * off with {@code OXIA_CHAOS_EPHEMERAL_EARLY_EXPIRY=off}.
   */
  private static final boolean EARLY_EXPIRY_CHECKED =
      !"off".equals(System.getenv("OXIA_CHAOS_EPHEMERAL_EARLY_EXPIRY"));

  private static final double PUT_THRESHOLD = 0.45;
  private static final double OWNER_GET_THRESHOLD = PUT_THRESHOLD + 0.20;
  private static final double GET_THRESHOLD = OWNER_GET_THRESHOLD + 0.25;
  static final double TOTAL_WEIGHT = GET_THRESHOLD + 0.10;

  /** Session and lifecycle timing; fixed per case rather than exposed as CLI options. */
  public record Settings(
      Duration sessionTimeout,
      Duration requestTimeout,
      Duration rotationInterval,
      Duration expirySlack) {

    public static final Settings DEFAULT =
        new Settings(
            Duration.ofSeconds(30),
            Duration.ofSeconds(10),
            Duration.ofMinutes(2),
            Duration.ofSeconds(30));

    /** How long an owner may take to connect before it is killed and started again. */
    public Duration startTimeout() {
      return requestTimeout.multipliedBy(6);
    }

    /** How long an owner may take to answer one request before it is treated as lost. */
    public Duration replyTimeout() {
      return requestTimeout.multipliedBy(3);
    }

    /** How long a graceful close may take before the owner is killed instead. */
    public Duration closeTimeout() {
      return requestTimeout;
    }

    /** A crashed owner's records must survive at least this long after the kill. */
    public Duration earliestExpiry() {
      return sessionTimeout.dividedBy(2);
    }

    /**
     * An ended owner's records must be gone by this deadline. A failover can restart the session
     * timer on the new leader, so allow two timeouts plus slack.
     */
    public Duration expiryDeadline() {
      return sessionTimeout.multipliedBy(2).plus(expirySlack);
    }

    /**
     * How long requests must have kept succeeding before records still present past the deadline
     * count as leaked. Oxia expires a session a timeout after the later of its last keep-alive and
     * the last leader change of its shard, then commits the delete: a leader that expired the
     * session but could not commit the delete leaves it to a new leader, which starts the timeout
     * again, and a stalled cluster commits late. While requests fail, the deadline waits.
     */
    public Duration quietWindow() {
      return sessionTimeout.plus(expirySlack);
    }

    /** Records still present this long after the end are leaked, whatever the faults. */
    public Duration expiryCeiling() {
      return expiryDeadline().multipliedBy(6);
    }
  }

  private final Options options;
  private final String runId;
  private final String namespace;
  private final SyncOxiaClient observer;
  private final Metrics metrics;
  private final Telemetry telemetry;
  private final Settings settings;
  private final RetryPolicy<Object> retryPolicy;
  private final RetryPolicy<Object> spawnPolicy;
  private final Timeout<Object> observerAttemptTimeout;
  private final ValueGenerator valueGenerator;
  private final List<Slot> slots;
  // The records live owners must hold, by key.
  private final ConcurrentSkipListMap<String, EphemeralRecord> reference;

  private boolean finishing;
  private boolean faulted;
  private long lastFaultNanos;
  private long operationCount;
  private long checkpointCount;
  private long rotationCount;

  public Ephemeral(final CaseContext context, final Settings settings) {
    this.options = context.options();
    this.runId = context.runId();
    this.namespace = context.namespace();
    this.observer = context.client();
    this.metrics = context.metrics();
    this.telemetry =
        new Telemetry(context.tracer(Options.EPHEMERAL), context.metrics(), Options.EPHEMERAL);
    this.settings = settings;
    this.retryPolicy =
        RetryUtils.retryPolicy(
            context.retryTimeout(),
            (final Throwable error) ->
                error instanceof final OwnerOperationException owner && owner.retryable());
    this.spawnPolicy =
        RetryPolicy.builder()
            .handle(IllegalStateException.class)
            .withBackoff(INITIAL_RETRY_DELAY, MAX_RETRY_DELAY)
            .withMaxAttempts(-1)
            .withMaxDuration(context.retryTimeout())
            .build();
    this.observerAttemptTimeout =
        RetryUtils.attemptTimeout(OBSERVER_ATTEMPT_TIMEOUT, context.retryTimeout());
    this.valueGenerator = new ValueGenerator(options.seed());
    final List<Slot> created = new ArrayList<>(SLOT_NAMES.size());
    for (int index = 0; index < SLOT_NAMES.size(); index++) {
      final String name = SLOT_NAMES.get(index);
      created.add(
          new Slot(
              name,
              "/oxia-chaos/runs/" + runId + "/ephemeral/" + name + "/key-",
              slotKeyCount(options.keyCount(), SLOT_NAMES.size(), index)));
    }
    this.slots = List.copyOf(created);
    this.reference = new ConcurrentSkipListMap<>();
    metrics.observeReferenceKeys(reference::size);
  }

  @Override
  public String name() {
    return Options.EPHEMERAL;
  }

  /** Runs warmup, the timed workload, a final checkpoint and the final owner expiry checks. */
  @Override
  public void start() throws InterruptedException {
    doWarmUp();
    doWorkload();
    while (true) {
      try {
        awaitDrains();
        doCheckpoint(Checkpoint.FINAL);
        break;
      } catch (final OwnerUnavailableException error) {
        ownerLost(error);
      }
    }
    // End one owner of each kind and wait until their records are gone
    finishing = true;
    final List<Operation> finalModes = List.of(Operation.OWNER_CRASH, Operation.OWNER_CLOSE);
    for (int index = 0; index < slots.size(); index++) {
      final Slot slot = slots.get(index);
      if (slot.owner == null) {
        continue;
      }
      try {
        endOwner(slot, finalModes.get(index));
      } catch (final OwnerUnavailableException error) {
        ownerLost(error);
      }
    }
    awaitDrains();
    LOGGER
        .atInfo()
        .addKeyValue("run_id", runId)
        .addKeyValue("operations", operationCount)
        .addKeyValue("checkpoints", checkpointCount)
        .addKeyValue("rotations", rotationCount)
        .log("ephemeral completed");
  }

  /** Starts an owner for every slot, which fills its slice with ephemeral records. */
  private void doWarmUp() {
    for (final Slot slot : slots) {
      spawn(slot);
    }
  }

  private void doWorkload() throws InterruptedException {
    final long started = System.nanoTime();
    final long deadline = addSaturated(started, options.duration().toNanos());
    long nextCheckpoint = addSaturated(started, options.checkpointInterval().toNanos());
    long nextRotation = addSaturated(started, settings.rotationInterval().toNanos());
    final RatePacer pacer = new RatePacer(options.rate());
    final SplittableRandom random = new SplittableRandom(options.seed());

    while (System.nanoTime() < deadline) {
      try {
        for (final Slot slot : slots) {
          if (slot.drain != null && System.nanoTime() >= slot.nextPoll) {
            pollDrain(slot);
          }
        }
        if (System.nanoTime() >= nextRotation && slots.stream().allMatch(Slot::alive)) {
          final Slot slot = slots.get((int) (rotationCount % slots.size()));
          endOwner(slot, random.nextBoolean() ? Operation.OWNER_CRASH : Operation.OWNER_CLOSE);
          rotationCount++;
          nextRotation = addSaturated(System.nanoTime(), settings.rotationInterval().toNanos());
        }

        final List<Slot> alive = slots.stream().filter(Slot::alive).toList();
        if (alive.isEmpty()) {
          Thread.sleep(DRAIN_POLL_INTERVAL);
          continue;
        }
        pacer.beforeOperation();
        if (System.nanoTime() >= deadline) {
          break;
        }
        final Slot slot = alive.get(random.nextInt(alive.size()));
        final int index = random.nextInt(slot.keyCount);
        final String key = slot.key(index);
        final Operation operation = selectOperation(random.nextDouble(TOTAL_WEIGHT));
        switch (operation) {
          case EPHEMERAL_PUT -> {
            final byte[] value = valueGenerator.next(index, operationCount);
            telemetry.observe(
                operation,
                key,
                () -> {
                  final OwnedVersion version = ownerCall(() -> slot.owner.put(key, value));
                  reference.put(
                      key,
                      new EphemeralRecord(
                          key, value, slot.owner.clientIdentifier(), owned(key, version)));
                });
          }
          case OWNER_GET ->
              telemetry.observe(
                  operation, key, () -> verify(slot, key, ownerCall(() -> slot.owner.get(key))));
          case GET ->
              telemetry.observe(
                  operation,
                  key,
                  () ->
                      verify(
                          slot,
                          key,
                          Failsafe.with(retryPolicy, observerAttemptTimeout)
                              .get(
                                  () ->
                                      tracked(
                                          () ->
                                              Optional.ofNullable(observer.get(key))
                                                  .map(Ephemeral::owned)))));
          case DELETE ->
              telemetry.observe(
                  operation,
                  key,
                  () -> {
                    ownerCall(() -> slot.owner.delete(key));
                    reference.remove(key);
                  });
          default -> throw new IllegalStateException("unreachable operation: " + operation);
        }
        operationCount++;

        final long now = System.nanoTime();
        if (now >= nextCheckpoint && now < deadline) {
          doCheckpoint(Checkpoint.PERIODIC);
          nextCheckpoint = addSaturated(System.nanoTime(), options.checkpointInterval().toNanos());
        }
      } catch (final OwnerUnavailableException error) {
        ownerLost(error);
      }
    }
  }

  private void doCheckpoint(final Checkpoint checkpoint) {
    final long started = System.nanoTime();
    telemetry.checkpoint(
        checkpoint,
        () -> {
          int keys = 0;
          for (final Slot slot : slots) {
            if (slot.alive()) {
              keys += verifySlot(slot);
            }
          }
          checkpointCount++;
          LOGGER
              .atInfo()
              .addKeyValue("run_id", runId)
              .addKeyValue("kind", checkpoint.label())
              .addKeyValue("keys", keys)
              .addKeyValue("operations", operationCount)
              .addKeyValue("duration_ms", elapsedMillis(started))
              .log("ephemeral checkpoint passed");
          return keys;
        });
  }

  /** Closes the owners that are still running and deletes every record the case wrote. */
  @Override
  public void close() {
    for (final Slot slot : slots) {
      if (slot.owner != null) {
        slot.owner.close();
        slot.owner = null;
      }
    }
    for (final Slot slot : slots) {
      observerCall(() -> observer.deleteRange(slot.prefix, slot.end()));
    }
    reference.clear();
    LOGGER.atInfo().addKeyValue("run_id", runId).log("ephemeral cleanup completed");
  }

  private long owned(final String key, final OwnedVersion version) {
    if (version.sessionId().isEmpty()) {
      throw ViolationException.operationMismatch(
          Operation.EPHEMERAL_PUT, key, "a session id", "none");
    }
    return version.sessionId().get();
  }

  /**
   * Compares an observed record with the reference. A record missing while its owner is alive is a
   * violation only if the owner still holds the session that wrote it. Rewriting the record reveals
   * the owner's current session on that shard; a new session means the old one legitimately
   * expired, for example during a long fault.
   */
  private void verify(final Slot slot, final String key, final Optional<OwnedValue> actual) {
    final EphemeralRecord expected = reference.get(key);
    if (expected == null) {
      if (actual.isPresent()) {
        throw ViolationException.operationMismatch(
            Operation.GET, key, "absent", describe(actual.get()));
      }
      return;
    }
    if (actual.isPresent()) {
      if (!matches(expected, actual.get())) {
        throw ViolationException.operationMismatch(
            Operation.GET, key, expected.toString(), describe(actual.get()));
      }
      return;
    }
    final OwnedVersion version = ownerCall(() -> slot.owner.put(key, expected.value()));
    final long current = owned(key, version);
    if (current == expected.sessionId()) {
      throw ViolationException.ephemeralLost(key, expected.sessionId());
    }
    metrics.recordSessionReplacement();
    LOGGER
        .atWarn()
        .addKeyValue("owner", expected.owner())
        .addKeyValue("key", key)
        .addKeyValue("previous_session", expected.sessionId())
        .addKeyValue("current_session", current)
        .log("ephemeral owner session was replaced");
    reference.put(key, expected.withSessionId(current));
  }

  /** Verifies every record of a live owner's slice and returns how many are expected. */
  private int verifySlot(final Slot slot) {
    final Map<String, OwnedValue> present = scan(slot);
    final List<EphemeralRecord> expected =
        List.copyOf(reference.subMap(slot.prefix, slot.end()).values());
    for (final EphemeralRecord record : expected) {
      verify(slot, record.key(), Optional.ofNullable(present.remove(record.key())));
    }
    if (!present.isEmpty()) {
      throw ViolationException.checkpointMismatch(
          SummaryUtils.summarize(expected), "unexpected " + describe(present));
    }
    return expected.size();
  }

  /** Ends an owner and starts tracking how its records disappear. */
  private void endOwner(final Slot slot, final Operation mode) throws InterruptedException {
    verifySlot(slot);
    final Map<String, EphemeralRecord> expected =
        new LinkedHashMap<>(reference.subMap(slot.prefix, slot.end()));
    reference.subMap(slot.prefix, slot.end()).clear();
    final String owner = slot.owner.clientIdentifier();
    final long ended;
    if (mode == Operation.OWNER_CRASH) {
      ended = System.nanoTime();
      slot.owner.crash();
    } else {
      if (!slot.owner.closeGracefully(settings.closeTimeout())) {
        LOGGER.atWarn().addKeyValue("owner", owner).log("ephemeral owner was killed during close");
      }
      // Measure from when the owner was gone, so a slow close cannot eat the expiry window.
      ended = System.nanoTime();
    }
    slot.owner = null;
    final boolean checkEarlyExpiry =
        EARLY_EXPIRY_CHECKED
            && checksEarlyExpiry(
                mode,
                faulted ? Optional.of(Duration.ofNanos(ended - lastFaultNanos)) : Optional.empty(),
                settings.sessionTimeout());
    slot.drain = new Drain(mode, owner, expected, ended, checkEarlyExpiry);
    LOGGER
        .atInfo()
        .addKeyValue("owner", owner)
        .addKeyValue("mode", mode.label())
        .addKeyValue("keys", expected.size())
        .log("ephemeral owner ended");
    // Scan right away so a crashed owner's records are seen before any expiry is allowed.
    pollDrain(slot);
  }

  /**
   * Handles an owner process that died or stopped responding. Its last request may or may not have
   * been applied, so its slice drains leniently: remaining records only need to belong to it.
   */
  private void ownerLost(final OwnerUnavailableException error) {
    final Slot slot =
        slots.stream()
            .filter(
                (final Slot candidate) ->
                    candidate.owner != null
                        && candidate.owner.clientIdentifier().equals(error.clientIdentifier()))
            .findFirst()
            .orElseThrow(() -> error);
    faulted = true;
    lastFaultNanos = System.nanoTime();
    final Map<String, EphemeralRecord> expected =
        new LinkedHashMap<>(reference.subMap(slot.prefix, slot.end()));
    reference.subMap(slot.prefix, slot.end()).clear();
    slot.owner.close();
    slot.owner = null;
    slot.drain =
        new Drain(
            Operation.OWNER_LOST, error.clientIdentifier(), expected, System.nanoTime(), false);
    slot.nextPoll = System.nanoTime();
    LOGGER
        .atWarn()
        .addKeyValue("owner", error.clientIdentifier())
        .addKeyValue("keys", expected.size())
        .setCause(error)
        .log("ephemeral owner lost");
  }

  /** Polls the draining slices until every one of them is empty. */
  private void awaitDrains() throws InterruptedException {
    while (slots.stream().anyMatch((final Slot slot) -> slot.drain != null)) {
      for (final Slot slot : slots) {
        if (slot.drain != null && System.nanoTime() >= slot.nextPoll) {
          pollDrain(slot);
        }
      }
      Thread.sleep(DRAIN_POLL_INTERVAL);
    }
  }

  /** Checks one draining slice: records may only vanish, and only inside the allowed window. */
  private void pollDrain(final Slot slot) {
    final Drain drain = slot.drain;
    final long scanStarted = System.nanoTime();
    final Map<String, OwnedValue> present = scan(slot);
    final long scanEnded = System.nanoTime();

    for (final Map.Entry<String, OwnedValue> entry : present.entrySet()) {
      final EphemeralRecord expected = drain.records.get(entry.getKey());
      if (drain.mode == Operation.OWNER_LOST) {
        if (!entry.getValue().version().clientIdentifier().equals(Optional.of(drain.owner))) {
          throw ViolationException.operationMismatch(
              drain.mode, entry.getKey(), "owner=" + drain.owner, describe(entry.getValue()));
        }
      } else if (expected == null || !matches(expected, entry.getValue())) {
        throw ViolationException.operationMismatch(
            drain.mode,
            entry.getKey(),
            expected == null ? "absent" : expected.toString(),
            describe(entry.getValue()));
      }
    }
    final long elapsedMillis = elapsedMillis(drain.endedNanos);
    switch (judgeDrain(
        settings,
        drain.checkEarlyExpiry,
        drain.records.size(),
        present.size(),
        Duration.ofNanos(scanStarted - drain.endedNanos),
        Duration.ofNanos(scanEnded - drain.endedNanos),
        faulted
            ? Optional.of(Duration.ofNanos(Math.max(0, scanStarted - lastFaultNanos)))
            : Optional.empty())) {
      case EARLY_EXPIRY ->
          throw ViolationException.earlyExpiry(
              drain.owner, drain.records.size(), present.size(), elapsedMillis);
      case LEAKED -> {
        metrics.recordOperation(drain.mode.label(), "error", elapsedSeconds(drain.endedNanos));
        throw ViolationException.ephemeralLeaked(drain.owner, describe(present), elapsedMillis);
      }
      case DRAINED -> {
        metrics.recordOperation(drain.mode.label(), "success", elapsedSeconds(drain.endedNanos));
        LOGGER
            .atInfo()
            .addKeyValue("owner", drain.owner)
            .addKeyValue("mode", drain.mode.label())
            .addKeyValue("keys", drain.records.size())
            .addKeyValue("elapsed_ms", elapsedMillis)
            .log("ephemeral owner records removed");
        slot.drain = null;
        if (!finishing) {
          spawn(slot);
        }
        return;
      }
      case WAITING -> {}
    }
    slot.nextPoll = addSaturated(System.nanoTime(), DRAIN_POLL_INTERVAL.toNanos());
  }

  /** Starts a new owner generation for the slice and fills the slice with ephemeral records. */
  private void spawn(final Slot slot) {
    slot.generation++;
    final String identifier =
        String.format(
            Locale.ROOT, "oxia-chaos/%s/ephemeral/%s/%d", runId, slot.name, slot.generation);
    final long started = System.nanoTime();
    slot.owner =
        Failsafe.with(spawnPolicy)
            .get(
                () ->
                    Owner.start(
                        options.serviceAddress(),
                        namespace,
                        identifier,
                        settings.sessionTimeout(),
                        settings.requestTimeout(),
                        settings.startTimeout(),
                        settings.replyTimeout()));
    for (int index = 0; index < slot.keyCount; index++) {
      final String key = slot.key(index);
      final byte[] value = valueGenerator.warmup(index);
      final OwnedVersion version = ownerCall(() -> slot.owner.put(key, value));
      reference.put(
          key, new EphemeralRecord(key, value, slot.owner.clientIdentifier(), owned(key, version)));
    }
    LOGGER
        .atInfo()
        .addKeyValue("owner", identifier)
        .addKeyValue("pid", slot.owner.pid())
        .addKeyValue("keys", slot.keyCount)
        .addKeyValue("duration_ms", elapsedMillis(started))
        .log("ephemeral owner started");
  }

  private Map<String, OwnedValue> scan(final Slot slot) {
    final Map<String, OwnedValue> present = new LinkedHashMap<>();
    observerCall(
        () -> {
          present.clear();
          try (final CloseableIterable<GetResult> results =
              observer.rangeScan(slot.prefix, slot.end())) {
            for (final GetResult result : results) {
              present.put(result.key(), owned(result));
            }
          }
        });
    return present;
  }

  private void observerCall(final Runnable action) {
    Failsafe.with(retryPolicy, observerAttemptTimeout)
        .run(
            () ->
                tracked(
                    () -> {
                      action.run();
                      return null;
                    }));
  }

  // Owner requests are not interrupted by Failsafe: the owner bounds each reply itself and is
  // treated as lost when it does not answer, since a late reply would desynchronize the stream.
  private <T> T ownerCall(final Supplier<T> action) {
    return Failsafe.with(retryPolicy).get(() -> tracked(action));
  }

  /** Runs one attempt and remembers when any attempt last failed. */
  private <T> T tracked(final Supplier<T> attempt) {
    try {
      return attempt.get();
    } catch (final RuntimeException error) {
      faulted = true;
      lastFaultNanos = System.nanoTime();
      throw error;
    }
  }

  /**
   * Decides what one scan of an ended owner's slice means. Bounds are checked conservatively: a
   * scan proves records were already gone when it ended and were still present when it started.
   * Past the deadline, records have leaked only once requests have kept succeeding for the quiet
   * window ({@code sinceLastFaultAtScanStart}, empty when nothing failed), or past the ceiling.
   */
  static DrainVerdict judgeDrain(
      final Settings settings,
      final boolean checkEarlyExpiry,
      final int expected,
      final int present,
      final Duration sinceEndAtScanStart,
      final Duration sinceEndAtScanEnd,
      final Optional<Duration> sinceLastFaultAtScanStart) {
    if (checkEarlyExpiry
        && present < expected
        && sinceEndAtScanEnd.compareTo(settings.earliestExpiry()) < 0) {
      return DrainVerdict.EARLY_EXPIRY;
    }
    if (present == 0) {
      return DrainVerdict.DRAINED;
    }
    if (sinceEndAtScanStart.compareTo(settings.expiryCeiling()) > 0) {
      return DrainVerdict.LEAKED;
    }
    final boolean quiet =
        sinceLastFaultAtScanStart
            .map((final Duration since) -> since.compareTo(settings.quietWindow()) > 0)
            .orElse(true);
    if (quiet && sinceEndAtScanStart.compareTo(settings.expiryDeadline()) > 0) {
      return DrainVerdict.LEAKED;
    }
    return DrainVerdict.WAITING;
  }

  /**
   * The server times a session out from its last heartbeat, not from the kill. A fault shortly
   * before the kill may have stopped heartbeats early, so the lower bound only applies to a crash
   * that follows a full session timeout without failed requests.
   */
  static boolean checksEarlyExpiry(
      final Operation mode,
      final Optional<Duration> sinceLastFault,
      final Duration sessionTimeout) {
    return mode == Operation.OWNER_CRASH
        && sinceLastFault
            .map((final Duration since) -> since.compareTo(sessionTimeout) > 0)
            .orElse(true);
  }

  /** Splits the key count across slots, giving the remainder to the first slots. */
  static int slotKeyCount(final int keyCount, final int slots, final int slot) {
    return keyCount / slots + (slot < keyCount % slots ? 1 : 0);
  }

  static Operation selectOperation(final double selected) {
    if (selected < PUT_THRESHOLD) {
      return Operation.EPHEMERAL_PUT;
    }
    if (selected < OWNER_GET_THRESHOLD) {
      return Operation.OWNER_GET;
    }
    if (selected < GET_THRESHOLD) {
      return Operation.GET;
    }
    return Operation.DELETE;
  }

  static boolean matches(final EphemeralRecord expected, final OwnedValue actual) {
    return Arrays.equals(expected.value(), actual.value())
        && actual.version().sessionId().equals(Optional.of(expected.sessionId()))
        && actual.version().clientIdentifier().equals(Optional.of(expected.owner()));
  }

  private static OwnedValue owned(final GetResult result) {
    return new OwnedValue(
        result.value(),
        new OwnedVersion(result.version().sessionId(), result.version().clientIdentifier()));
  }

  private static String describe(final OwnedValue value) {
    return "value="
        + Base64.getEncoder().encodeToString(value.value())
        + ", sessionId="
        + value.version().sessionId().map(String::valueOf).orElse("none")
        + ", owner="
        + value.version().clientIdentifier().orElse("none");
  }

  private static String describe(final Map<String, OwnedValue> records) {
    return SummaryUtils.summarize(
        records.entrySet().stream()
            .map(
                (final Map.Entry<String, OwnedValue> entry) ->
                    entry.getKey() + "{" + describe(entry.getValue()) + "}")
            .toList());
  }

  enum DrainVerdict {
    WAITING,
    DRAINED,
    EARLY_EXPIRY,
    LEAKED
  }

  private static final class Slot {

    private final String name;
    private final String prefix;
    private final int keyCount;
    private int generation;
    private Owner owner;
    private Drain drain;
    private long nextPoll;

    private Slot(final String name, final String prefix, final int keyCount) {
      this.name = name;
      this.prefix = prefix;
      this.keyCount = keyCount;
    }

    private String key(final int index) {
      return prefix + String.format(Locale.ROOT, "%08d", index);
    }

    private String end() {
      return prefix + "~";
    }

    private boolean alive() {
      return owner != null;
    }
  }

  private record Drain(
      Operation mode,
      String owner,
      Map<String, EphemeralRecord> records,
      long endedNanos,
      boolean checkEarlyExpiry) {

    private Drain {
      Objects.requireNonNull(mode, "mode");
      records = Map.copyOf(records);
    }
  }
}
