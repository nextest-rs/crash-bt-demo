// SPDX-License-Identifier: 0BSD
// TODO-RAINCLAUDE: demo tests for the crash-backtrace wrapper prototype; see README.md.

#[test]
fn passes() {
    assert_eq!(2 + 2, 4);
}

#[test]
fn fails_normally() {
    assert_eq!(2 + 2, 5, "this test fails the ordinary way");
}

#[test]
fn segfaults() {
    // TODO-RAINCLAUDE: write to an invalid pointer to trigger SIGSEGV; write_volatile prevents elision.
    unsafe {
        let bad = 0x10 as *mut u64;
        std::ptr::write_volatile(bad, 0xdead_beef);
    }
}

#[test]
fn aborts() {
    // TODO-RAINCLAUDE: abort() raises SIGABRT, which never produces a Rust backtrace on its own.
    std::process::abort();
}

#[test]
fn nested_segfault() {
    // TODO-RAINCLAUDE: crash a few frames deep to show the backtrace is meaningful.
    deep_a();
}

fn deep_a() {
    deep_b();
}

fn deep_b() {
    unsafe {
        let bad = std::ptr::null_mut::<u64>();
        std::ptr::write_volatile(bad, 1);
    }
}
