// PRIMES_EBT.JS — JavaScript compiled via EBT (Early-Before-Translation) to native ARMv7 -O3!
// Compare against interpreted QuickJS on the exact same Raspberry Pi 2B!
// Deploy in 18ms: ./tools/rexc.py examples/primes_ebt.js --deploy 10.0.0.155

function is_prime(n) {
    if (n < 2) { return 0; }
    let d = 2;
    while (d * d <= n) {
        if (n % d == 0) { return 0; }
        d = d + 1;
    }
    return 1;
}

function main() {
    let p = pid();
    let t0 = now_ms();
    let count = 0;
    let n = 2;
    while (n < 250000) {
        if (is_prime(n) == 1) { count = count + 1; }
        n = n + 1;
    }
    let dt = now_ms() - t0;
    print("[JS-EBT] Native ARMv7! pid=", p, " core=", cpu(), " primes<250k=", count, " in ", dt, "ms");
    return 0;
}
