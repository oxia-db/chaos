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

import io.oxia.chaos.util.KeyGenerator;
import io.oxia.chaos.util.ValueGenerator;
import io.oxia.client.api.SyncOxiaClient;
import java.util.concurrent.ConcurrentSkipListMap;

/** What the operation strategies share: Oxia, the reference it must match, and the keys. */
public record Workload(
    SyncOxiaClient client,
    ConcurrentSkipListMap<String, StoredRecord> reference,
    KeyGenerator keyGenerator,
    ValueGenerator valueGenerator,
    int keyCount) {}
