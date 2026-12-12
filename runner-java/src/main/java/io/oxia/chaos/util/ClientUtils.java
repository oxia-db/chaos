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
package io.oxia.chaos.util;

import io.oxia.client.api.OxiaClientBuilder;
import io.oxia.client.api.SyncOxiaClient;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.function.Consumer;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/** Opens Oxia clients that a case uses for a single check. */
public final class ClientUtils {

  private static final Logger LOGGER = LoggerFactory.getLogger(ClientUtils.class);

  private ClientUtils() {}

  /**
   * Opens a new client from the builder, runs the check with it, then closes it.
   *
   * <p>Opening waits until the client receives its first shard assignments. The Java client waits
   * for them without a deadline, so the wait ends only when the calling thread is interrupted, such
   * as by an attempt timeout: the client is then closed once it opens, instead of leaking.
   */
  public static void withNewClient(
      final OxiaClientBuilder builder, final Consumer<SyncOxiaClient> check) {
    final CompletableFuture<SyncOxiaClient> opening = new CompletableFuture<>();
    Thread.ofVirtual()
        .name("oxia-chaos-client-open")
        .start(
            () -> {
              try {
                opening.complete(builder.syncClient());
              } catch (final Throwable error) {
                opening.completeExceptionally(error);
              }
            });
    final SyncOxiaClient client;
    try {
      client = opening.get();
    } catch (final InterruptedException error) {
      opening.thenAccept(ClientUtils::close);
      Thread.currentThread().interrupt();
      throw new IllegalStateException("interrupted while opening an Oxia client", error);
    } catch (final ExecutionException error) {
      throw new IllegalStateException("failed to open an Oxia client", error.getCause());
    }
    try {
      check.accept(client);
    } finally {
      close(client);
    }
  }

  private static void close(final SyncOxiaClient client) {
    try {
      client.close();
    } catch (final Exception error) {
      LOGGER.atWarn().setCause(error).log("Failed to close an Oxia client");
    }
  }
}
