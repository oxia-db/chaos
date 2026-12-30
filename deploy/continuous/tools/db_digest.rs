// Copyright 2026 The Oxia Authors
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! A local check of the shard databases of a data server, for comparing the
//! replicas of a shard: prints, for each shard database under
//! `<data_dir>/<namespace>/`, its commit offset, its stored checksum, the
//! number of keys and a digest of every key and value of a list (internal keys
//! included), and the number of raw keys of the store and a digest of them.
//!
//! The digests are FNV-1a 64. A store written by the Go server (Pebble) opens
//! with the key encoding of its marker, as the data server opens it.
//!
//! Usage: `db_digest <data_dir> <namespace> <shard>...`

#![allow(clippy::unwrap_used, reason = "tests and developer tools may panic")]
#![allow(missing_docs)]

use std::path::PathBuf;

use oxia_dataserver::db::Db;
use oxia_dataserver::db::kvstore::{Factory, FactoryOptions, StoreEnv};
use oxia_proto::io::oxia::proto::v1::ListRequestView;
use oxia_runtime::Runtime;
use roble::FileFs;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let data_dir = PathBuf::from(&args[1]);
    let namespace = args[2].clone();
    let shards: Vec<i64> = args[3..].iter().map(|s| s.parse().unwrap()).collect();
    Runtime::block_on_compio(|runtime| async move {
        let factory = Factory::new(
            StoreEnv::new(FileFs, runtime.clone()),
            FactoryOptions {
                data_dir,
                cache_size_mb: 16,
                use_wal: false,
                sync_data: false,
            },
        );
        for shard in shards {
            let db = Db::open(&factory, &namespace, shard, None).await.unwrap();
            let commit_offset = db.read_commit_offset().await.unwrap();
            // With the hierarchical sorting, a key sorts by its number of '/'
            // first: an end with 64 of them covers every key
            let end = b"\xff/".repeat(64);
            let request = ListRequestView {
                start_inclusive: b"",
                end_exclusive: &end,
                include_internal_keys: true,
                ..Default::default()
            };
            let mut it = db.list(&request).await.unwrap();
            let (mut keys, mut digest) = (0u64, 0xcbf2_9ce4_8422_2325u64);
            while it.is_valid() {
                for byte in it.key().iter().chain([0u8].iter()).chain(it.value()) {
                    digest = (digest ^ u64::from(*byte)).wrapping_mul(0x100_0000_01b3);
                }
                keys += 1;
                it.next().await.unwrap();
            }
            drop(it);
            let mut raw = db.key_prefix_iterator(b"", b"").unwrap();
            let (mut raw_keys, mut raw_digest) = (0u64, 0xcbf2_9ce4_8422_2325u64);
            let mut valid = raw.seek_ge(b"").await.unwrap();
            while valid {
                for byte in raw.key() {
                    raw_digest = (raw_digest ^ u64::from(*byte)).wrapping_mul(0x100_0000_01b3);
                }
                raw_keys += 1;
                valid = raw.next().await.unwrap();
            }
            drop(raw);
            println!(
                "shard={shard} commit_offset={commit_offset} checksum={:08x} keys={keys} digest={digest:016x} raw_keys={raw_keys} raw_digest={raw_digest:016x}",
                db.checksum().value()
            );
            db.close().await.unwrap();
        }
    })
    .unwrap();
}
