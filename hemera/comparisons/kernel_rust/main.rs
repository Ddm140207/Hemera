// Optimized Rust language-benchmark kernel: single-pass byte scanning over the
// events file, direct JSON construction into one Vec<u8>, append to journal.log
// + sync_data (skipped with KERNEL_NOSYNC=1), atomic meta.json snapshot (temp +
// rename, no fsync). Same observable output as kernel_blood and kernel_python.
use std::env;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;
use std::time::Instant;

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() < 3 {
        eprintln!("usage: kernel_rust <counter|notes> <events.tsv> <outdir>");
        std::process::exit(2);
    }
    let mode = &args[0];
    let evpath = &args[1];
    let outdir = Path::new(&args[2]);
    let t0 = Instant::now();
    let data = match fs::read(evpath) {
        Ok(d) => d,
        Err(e) => {
            eprintln!("cannot read events: {e}");
            std::process::exit(1);
        }
    };
    let mut count: u64 = 0;
    let state: Vec<u8>;
    if mode == "counter" {
        let mut value: u64 = 0;
        let mut cur: u64 = 0;
        let mut after_tab = false;
        for &b in &data {
            if b == b'\t' {
                after_tab = true;
                count += 1;
                cur = 0;
            } else if b == b'\n' {
                if after_tab {
                    value += cur;
                }
                cur = 0;
                after_tab = false;
            } else if after_tab && b.is_ascii_digit() {
                cur = cur * 10 + (b - b'0') as u64;
            }
        }
        state = format!("{{\"count\":{value}}}").into_bytes();
    } else {
        let mut out: Vec<u8> = Vec::with_capacity(data.len() + 32);
        out.extend_from_slice(b"{\"notes\":[");
        let mut after_tab = false;
        let mut first = true;
        let mut start: usize = 0;
        for (i, &b) in data.iter().enumerate() {
            if b == b'\t' {
                after_tab = true;
                count += 1;
                start = i + 1;
            } else if after_tab && b == b'\n' {
                let mut end = i;
                if end > start && data[end - 1] == b'\r' {
                    end -= 1;
                }
                if !first {
                    out.push(b',');
                }
                first = false;
                out.push(b'"');
                out.extend_from_slice(&data[start..end]);
                out.push(b'"');
                after_tab = false;
            }
        }
        out.extend_from_slice(b"]}");
        state = out;
    }
    {
        let mut j = OpenOptions::new()
            .create(true)
            .append(true)
            .open(outdir.join("journal.log"))
            .expect("open journal");
        j.write_all(&state).unwrap();
        j.write_all(b"\n").unwrap();
        if env::var("KERNEL_NOSYNC").map(|v| v != "1").unwrap_or(true) {
            j.sync_data().unwrap();
        }
    }
    {
        let tmp = outdir.join("meta.json.tmp");
        let mut f = fs::File::create(&tmp).unwrap();
        f.write_all(&state).unwrap();
        drop(f);
        fs::rename(&tmp, outdir.join("meta.json")).unwrap();
    }
    let elapsed_us = t0.elapsed().as_micros() as u64;
    println!(
        "{{\"lang\":\"rust\",\"mode\":\"{mode}\",\"events\":{count},\"elapsed_us\":{elapsed_us},\"output_bytes\":{}}}",
        state.len()
    );
}
