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
package io.oxia.chaos.testcase.basickv.read;

import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

import io.oxia.chaos.error.ViolationException;
import io.oxia.chaos.ops.Operation;
import io.oxia.chaos.testcase.basickv.StoredRecord;
import io.oxia.chaos.testcase.basickv.Workload;
import io.oxia.chaos.util.KeyGenerator;
import io.oxia.client.api.GetResult;
import io.oxia.client.api.SyncOxiaClient;
import io.oxia.client.api.Version;
import java.nio.charset.StandardCharsets;
import java.util.Optional;
import java.util.SplittableRandom;
import java.util.concurrent.ConcurrentSkipListMap;
import org.junit.jupiter.api.Test;

class OrderedGetTest {

  private static final KeyGenerator KEYS = new KeyGenerator("ordered-get-test");
  private static final String KEY = KEYS.key(0);
  private static final byte[] VALUE = "value".getBytes(StandardCharsets.UTF_8);

  @Test
  void acceptsTheValueAndVersionOfTheLastWrite() throws Exception {
    final OrderedGet get = getReturning(7);

    assertThatCode(() -> get.plan(new SplittableRandom(1), 0, 0).attempt().run())
        .doesNotThrowAnyException();
  }

  @Test
  void rejectsTheRightValueWithAnotherVersion() throws Exception {
    final OrderedGet get = getReturning(8);

    assertThatThrownBy(() -> get.plan(new SplittableRandom(1), 0, 0).attempt().run())
        .isInstanceOf(ViolationException.class);
  }

  private static OrderedGet getReturning(final long versionId) throws Exception {
    final ConcurrentSkipListMap<String, StoredRecord> reference = new ConcurrentSkipListMap<>();
    reference.put(KEY, new StoredRecord(KEY, VALUE, 7));
    final SyncOxiaClient client = mock(SyncOxiaClient.class);
    when(client.get(eq(KEY), any()))
        .thenReturn(
            new GetResult(
                KEY, VALUE, new Version(versionId, 0, 0, 0, Optional.empty(), Optional.empty())));
    return new OrderedGet(Operation.GET, 1, new Workload(client, reference, KEYS, null, 1));
  }
}
