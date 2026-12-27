// DINO.REX — Our own REX systems language compiled straight to native ARMv7 .rapp!
// Run on real Pi 2B in 18ms (zero reboot): ./tools/rexc.py examples/dino.rex --deploy 10.0.0.155

fn fib(n) {
    if (n < 2) { return n; }
    return fib(n - 1) + fib(n - 2);
}

fn main() {
    let p = pid();
    let t0 = now_ms();
    let f = fib(30);
    let dt = now_ms() - t0;
    print("[REX] Remote T-Rex ROARS! pid=", p, " core=", cpu(), " fib(30)=", f, " in ", dt, "ms");
    sleep(300);
    print("[REX] Done on core=", cpu(), "!");
    return 0;
}
