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

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.timeout;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

import io.oxia.client.api.OxiaClientBuilder;
import io.oxia.client.api.SyncOxiaClient;
import io.oxia.client.api.exceptions.OxiaException;
import io.oxia.client.api.exceptions.UnsupportedAuthenticationException;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;
import org.junit.jupiter.api.Test;

class ClientUtilsTest {

  @Test
  void closesTheClientAfterTheCheck() throws Exception {
    final SyncOxiaClient client = mock(SyncOxiaClient.class);
    final OxiaClientBuilder builder = mock(OxiaClientBuilder.class);
    when(builder.syncClient()).thenReturn(client);
    final AtomicReference<SyncOxiaClient> checked = new AtomicReference<>();

    ClientUtils.withNewClient(builder, checked::set);

    assertThat(checked).hasValue(client);
    verify(client).close();
  }

  @Test
  void closesTheClientWhenTheCheckFails() throws Exception {
    final SyncOxiaClient client = mock(SyncOxiaClient.class);
    final OxiaClientBuilder builder = mock(OxiaClientBuilder.class);
    when(builder.syncClient()).thenReturn(client);

    assertThatThrownBy(
            () ->
                ClientUtils.withNewClient(
                    builder,
                    (final SyncOxiaClient ignored) -> {
                      throw new IllegalArgumentException("check failed");
                    }))
        .isInstanceOf(IllegalArgumentException.class);
    verify(client).close();
  }

  @Test
  void keepsTheCauseOfAFailedOpen() throws Exception {
    final OxiaException cause = new UnsupportedAuthenticationException("no such method");
    final OxiaClientBuilder builder = mock(OxiaClientBuilder.class);
    when(builder.syncClient()).thenThrow(cause);

    assertThatThrownBy(() -> ClientUtils.withNewClient(builder, (final SyncOxiaClient c) -> {}))
        .isInstanceOf(IllegalStateException.class)
        .hasCause(cause);
  }

  @Test
  void closesAClientThatOpensAfterTheWaitWasInterrupted() throws Exception {
    final SyncOxiaClient client = mock(SyncOxiaClient.class);
    final CountDownLatch opening = new CountDownLatch(1);
    final CountDownLatch assigned = new CountDownLatch(1);
    final OxiaClientBuilder builder = mock(OxiaClientBuilder.class);
    when(builder.syncClient())
        .thenAnswer(
            invocation -> {
              opening.countDown();
              assigned.await();
              return client;
            });
    final AtomicReference<Throwable> failure = new AtomicReference<>();
    final Thread caller =
        Thread.ofVirtual()
            .start(
                () -> {
                  try {
                    ClientUtils.withNewClient(builder, (final SyncOxiaClient c) -> {});
                  } catch (final Throwable error) {
                    failure.set(error);
                  }
                });

    assertThat(opening.await(10, TimeUnit.SECONDS)).isTrue();
    caller.interrupt();
    caller.join(10_000);
    assertThat(failure.get()).isInstanceOf(IllegalStateException.class);

    assigned.countDown();
    verify(client, timeout(10_000)).close();
  }
}
