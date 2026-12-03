// Release-mode benchmarks for the Rust protocol crate.
//
//   cargo run --release -p hippo-proto --example bench
//
// Covers the per-frame crypto path, the handshake, and the JSON payloads that
// flow over the websocket (git history + long conversations).

use std::time::Instant;

use hippo_proto::crypto::{
    accept_client_handshake, finish_client_handshake, start_client_handshake,
};
use hippo_proto::messages::{
    ConversationTurn, GitChangedFile, GitCommitSummary, HostMessage, JobStatus,
};
use hippo_proto::DeviceKeypair;
use uuid::Uuid;

struct Row {
    group: &'static str,
    name: String,
    micros: f64,
    units: f64,
    unit: &'static str,
}

fn bench<F: FnMut()>(
    name: impl Into<String>,
    group: &'static str,
    iters: u32,
    units: f64,
    unit: &'static str,
    mut body: F,
) -> Row {
    // warmup
    for _ in 0..(iters / 10).max(1) {
        body();
    }
    let mut samples = Vec::with_capacity(5);
    for _ in 0..5 {
        let start = Instant::now();
        for _ in 0..iters {
            body();
        }
        samples.push(start.elapsed().as_secs_f64() * 1e6 / iters as f64);
    }
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap());
    Row {
        group,
        name: name.into(),
        micros: samples[samples.len() / 2],
        units,
        unit,
    }
}

fn fmt_count(v: f64) -> String {
    if v >= 1e9 {
        format!("{:.2}G", v / 1e9)
    } else if v >= 1e6 {
        format!("{:.2}M", v / 1e6)
    } else if v >= 1e3 {
        format!("{:.1}k", v / 1e3)
    } else {
        format!("{:.1}", v)
    }
}

fn payload(size: usize) -> Vec<u8> {
    (0..size)
        .map(|i| (i.wrapping_mul(31) % 251) as u8)
        .collect()
}

fn new_session() -> (hippo_proto::SessionCipher, hippo_proto::SessionCipher) {
    let host = DeviceKeypair::generate();
    let client = DeviceKeypair::generate();
    let host_id = Uuid::new_v4();
    let client_id = Uuid::new_v4();
    let (init, pending) = start_client_handshake(
        host_id,
        host.verifying_key(),
        client_id,
        "bench-client".to_string(),
        &client,
        Some("bench-secret".to_string()),
    );
    let (ack, host_cipher) = accept_client_handshake(&init, host_id, &host).expect("accept");
    let client_cipher = finish_client_handshake(pending, &ack).expect("finish");
    (client_cipher, host_cipher)
}

fn make_git_history(commits: usize, files_per_commit: usize, diff_files: usize) -> HostMessage {
    let mut diff = String::new();
    for f in 0..diff_files {
        diff.push_str(&format!(
            "diff --git a/lib/f{f}.rs b/lib/f{f}.rs\n--- a/lib/f{f}.rs\n+++ b/lib/f{f}.rs\n@@ -1,24 +1,32 @@\n"
        ));
        for i in 0..24 {
            if i % 3 == 2 {
                diff.push_str(&format!(
                    "-    let old_{i} = compute_{i}();\n+    let new_{i} = compute_new_{i}();\n"
                ));
                diff.push_str(&format!("+    let extra_{i} = compute_extra_{i}();\n"));
            } else {
                diff.push_str(&format!("     widget.build(context, index: {i});\n"));
            }
        }
    }
    let commits = (0..commits)
        .map(|c| GitCommitSummary {
            hash: format!("{c:040x}"),
            short_hash: format!("{c:07x}"),
            subject: format!("feat: synthetic commit {c}"),
            author: "Bench Author".to_string(),
            authored_at: "2026-11-29T12:00:00Z".to_string(),
            files: (0..files_per_commit)
                .map(|f| GitChangedFile {
                    path: format!("lib/module_{c}/file_{f}.rs"),
                    old_path: None,
                    status: "M".to_string(),
                    additions: 4 + f as u64,
                    deletions: f as u64 % 3,
                    is_binary: false,
                })
                .collect(),
            total_additions: 120 + c as u64,
            total_deletions: 10 + (c as u64 % 7),
        })
        .collect();
    HostMessage::GitHistory {
        workspace_id: "ws-bench".to_string(),
        is_git_repo: true,
        branch: Some("main".to_string()),
        working_files: (0..40)
            .map(|f| GitChangedFile {
                path: format!("lib/f{f}.rs"),
                old_path: None,
                status: "M".to_string(),
                additions: 10 + f as u64,
                deletions: f as u64 % 5,
                is_binary: false,
            })
            .collect(),
        working_diff: diff,
        commits,
        has_more_commits: true,
        offset: 0,
    }
}

fn make_conversation(turns: usize, output_chars: usize) -> HostMessage {
    let output = "## Answer\n\n".to_string()
        + &"The mobile client handles this incrementally. ".repeat(output_chars / 47);
    HostMessage::ConversationLoaded {
        conversation_id: "conv-bench".to_string(),
        workspace_id: "ws-bench".to_string(),
        adapter: "opencode".to_string(),
        turns: (0..turns)
            .map(|t| ConversationTurn {
                job_id: Uuid::new_v4(),
                adapter: "opencode".to_string(),
                prompt: format!("Explain step {t} of the implementation."),
                output: output.clone(),
                tools: vec!["read_file".into(), "run_command".into()],
                status: JobStatus::Completed,
                started_at: None,
                completed_at: None,
            })
            .collect(),
    }
}

fn main() {
    let mut rows: Vec<Row> = Vec::new();

    // --- crypto -------------------------------------------------------------
    let (mut client_cipher, mut _host_cipher) = new_session();
    for size in [256usize, 1024, 16 * 1024, 64 * 1024] {
        let data = payload(size);
        let iters = if size > 16384 { 200 } else { 2000 };
        let label = if size >= 1024 {
            format!("{:.0}KB", size as f64 / 1024.0)
        } else {
            format!("{size}B")
        };

        let cipher = &mut client_cipher;
        rows.push(bench(
            format!("SessionCipher.encrypt {label}"),
            "crypto",
            iters,
            size as f64,
            "B",
            || {
                std::hint::black_box(cipher.encrypt(&data).unwrap());
            },
        ));
    }

    // Fresh pair for decrypt (seq must line up with prebuilt host frames).
    let (mut client_cipher, mut host_cipher) = new_session();
    for size in [256usize, 1024, 16 * 1024, 64 * 1024] {
        let data = payload(size);
        let iters = if size > 16384 { 200 } else { 1000 };
        // bench() warms up and then runs five rounds; prebuild enough frames
        // for every decrypt call so sequence numbers stay in lockstep.
        let total_calls = (iters / 10).max(1) as usize + 5 * iters as usize;
        let frames: Vec<_> = (0..total_calls)
            .map(|_| host_cipher.encrypt(&data).unwrap())
            .collect();
        let label = if size >= 1024 {
            format!("{:.0}KB", size as f64 / 1024.0)
        } else {
            format!("{size}B")
        };
        let mut idx = 0usize;
        let cipher = &mut client_cipher;
        rows.push(bench(
            format!("SessionCipher.decrypt {label}"),
            "crypto",
            iters,
            size as f64,
            "B",
            || {
                std::hint::black_box(cipher.decrypt(&frames[idx]).unwrap());
                idx += 1;
            },
        ));
    }

    rows.push(bench(
        "full handshake (X25519+Ed25519+HKDF)",
        "crypto",
        200,
        1.0,
        "op",
        || {
            let host = DeviceKeypair::generate();
            let client = DeviceKeypair::generate();
            let host_id = Uuid::new_v4();
            let client_id = Uuid::new_v4();
            let (init, pending) = start_client_handshake(
                host_id,
                host.verifying_key(),
                client_id,
                "bench".to_string(),
                &client,
                Some("secret".to_string()),
            );
            let (ack, _) = accept_client_handshake(&init, host_id, &host).unwrap();
            std::hint::black_box(finish_client_handshake(pending, &ack).unwrap());
        },
    ));

    // --- JSON ---------------------------------------------------------------
    let git = make_git_history(60, 12, 10);
    let git_json = serde_json::to_string(&git).unwrap();
    let git_bytes = git_json.len() as f64;
    rows.push(bench(
        "serialize git_history (60 commits)",
        "json",
        300,
        git_bytes,
        "B",
        || {
            std::hint::black_box(serde_json::to_string(&git).unwrap());
        },
    ));
    rows.push(bench(
        "deserialize git_history (60 commits)",
        "json",
        300,
        git_bytes,
        "B",
        || {
            std::hint::black_box(serde_json::from_str::<HostMessage>(&git_json).unwrap());
        },
    ));

    let conv = make_conversation(200, 1800);
    let conv_json = serde_json::to_string(&conv).unwrap();
    let conv_bytes = conv_json.len() as f64;
    rows.push(bench(
        "serialize conversation (200 turns)",
        "json",
        50,
        conv_bytes,
        "B",
        || {
            std::hint::black_box(serde_json::to_string(&conv).unwrap());
        },
    ));
    rows.push(bench(
        "deserialize conversation (200 turns)",
        "json",
        50,
        conv_bytes,
        "B",
        || {
            std::hint::black_box(serde_json::from_str::<HostMessage>(&conv_json).unwrap());
        },
    ));

    // --- print --------------------------------------------------------------
    println!(
        "\n{:<8} | {:<44} | {:>10} | {:>16}",
        "group", "case", "median", "throughput"
    );
    println!("{}", "-".repeat(90));
    for r in &rows {
        let micros = if r.micros >= 1000.0 {
            format!("{:.2} ms", r.micros / 1000.0)
        } else {
            format!("{:.1} us", r.micros)
        };
        let throughput = if r.unit == "op" {
            format!("{} op/s", fmt_count(1e6 / r.micros))
        } else {
            format!("{} {}/s", fmt_count(r.units * 1e6 / r.micros), r.unit)
        };
        println!(
            "{:<8} | {:<44} | {:>10} | {:>16}",
            r.group, r.name, micros, throughput
        );
    }

    let json = format!(
        "{{\"suite\":\"rust\",\"results\":[{}]}}",
        rows.iter()
            .map(|r| format!(
                "{{\"group\":\"{}\",\"name\":\"{}\",\"micros_per_op\":{},\"units_per_op\":{},\"unit\":\"{}\",\"units_per_second\":{}}}",
                r.group,
                r.name,
                r.micros,
                r.units,
                r.unit,
                r.units * 1e6 / r.micros
            ))
            .collect::<Vec<_>>()
            .join(",")
    );
    println!("\nBENCH_JSON_BEGIN\n{json}\nBENCH_JSON_END");
}
