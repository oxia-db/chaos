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

import static org.assertj.core.api.Assertions.assertThat;

import io.oxia.chaos.ops.BatchType;
import io.oxia.chaos.ops.Operation;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.SplittableRandom;
import java.util.concurrent.ConcurrentSkipListMap;
import org.assertj.core.data.Offset;
import org.junit.jupiter.api.Test;

class BasicKvTest {

  // Only the weights matter to the distribution
  private static final List<OperationStrategy> STRATEGIES =
      BasicKv.strategies(new Workload(null, new ConcurrentSkipListMap<>(), null, null, 0));
  private static final double TOTAL_WEIGHT = BasicKv.totalWeight(STRATEGIES);

  @Test
  void followsTheNormalizedBasicKvDistribution() {
    final SplittableRandom random = new SplittableRandom(7);
    final Map<Operation, Integer> counts = new HashMap<>();
    final int samples = 250_000;

    for (int index = 0; index < samples; index++) {
      final Operation operation =
          BasicKv.select(STRATEGIES, random.nextDouble(TOTAL_WEIGHT)).operation();
      counts.merge(operation, 1, Integer::sum);
    }

    assertShare(counts, samples, Operation.PUT, 0.2837);
    assertShare(counts, samples, Operation.GET, 0.2128);
    assertShare(counts, samples, Operation.FLOOR, 0.0709);
    assertShare(counts, samples, Operation.CEILING, 0.0709);
    assertShare(counts, samples, Operation.LOWER, 0.0709);
    assertShare(counts, samples, Operation.HIGHER, 0.0709);
    assertShare(counts, samples, Operation.DELETE, 0.1135);
    assertShare(counts, samples, Operation.DELETE_RANGE, 0.0355);
    assertShare(counts, samples, Operation.RANGE_SCAN, 0.0709);
  }

  @Test
  void followsTheNormalizedBatchTypeDistribution() {
    final SplittableRandom random = new SplittableRandom(7);
    final Map<BatchType, Integer> counts = new HashMap<>();
    final int samples = 250_000;

    for (int index = 0; index < samples; index++) {
      final BatchType batchType =
          BasicKv.select(STRATEGIES, random.nextDouble(TOTAL_WEIGHT)).batchType();
      counts.merge(batchType, 1, Integer::sum);
    }

    assertShare(counts, samples, BatchType.WRITE, 0.3972);
    assertShare(counts, samples, BatchType.READ, 0.5674);
    assertShare(counts, samples, BatchType.DELETE_RANGE, 0.0355);
  }

  @Test
  void capsOnlyTheDeleteRangeBatches() {
    assertThat(BasicKv.maximumBatchSize(BatchType.WRITE, 100, 10_000)).isEqualTo(100);
    assertThat(BasicKv.maximumBatchSize(BatchType.WRITE, 100, 10)).isEqualTo(10);
    assertThat(BasicKv.maximumBatchSize(BatchType.READ, 100, 10)).isEqualTo(100);
    assertThat(BasicKv.maximumBatchSize(BatchType.DELETE_RANGE, 100, 10_000))
        .isEqualTo(BasicKv.MAXIMUM_DELETE_RANGE_BATCH_SIZE);
    assertThat(BasicKv.maximumBatchSize(BatchType.DELETE_RANGE, 2, 10_000)).isEqualTo(2);
  }

  private static <T> void assertShare(
      final Map<T, Integer> counts, final int samples, final T value, final double expected) {
    final double actual = counts.getOrDefault(value, 0) / (double) samples;
    assertThat(actual).isCloseTo(expected, Offset.offset(0.0025));
  }
}
