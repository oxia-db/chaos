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
package io.oxia.chaos.testcase.basickv;

import io.oxia.chaos.util.KeyValue;
import io.oxia.client.api.GetResult;

/**
 * A record as Oxia must hold it: the value of its last acknowledged write and the version id Oxia
 * acknowledged that write with. Every replica must keep that version id, also after a failover.
 */
public record StoredRecord(KeyValue keyValue, long versionId) {

  public StoredRecord(final String key, final byte[] value, final long versionId) {
    this(new KeyValue(key, value), versionId);
  }

  public static StoredRecord of(final GetResult result) {
    return new StoredRecord(result.key(), result.value(), result.version().versionId());
  }

  public String key() {
    return keyValue.key();
  }
}
