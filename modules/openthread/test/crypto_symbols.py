"""Verify actual ELF symbol bindings and report retained private ECP code."""

import argparse
import subprocess

PUBLIC_ECP = {
    "mbedtls_ecp_mul",
    "mbedtls_ecp_mul_restartable",
    "mbedtls_ecp_muladd",
    "mbedtls_ecp_muladd_restartable",
}
TLS_PREFIXES = (
    "mbedtls_ecp_", "mbedtls_internal_ecp_", "mbedtls_sha256_",
    "microzig_sw_ecp_", "microzig_ecp_", "microzig_sha_", "microzig_ref_",
)


def symbols(filename):
    output = subprocess.check_output(
        ["nm", "--defined-only", "--print-size", "--format=posix", filename],
        text=True,
    )
    for line in output.splitlines():
        fields = line.split()
        if len(fields) == 4:
            name, kind, _, size = fields
            yield name, kind, int(size, 16)


def require_text_definitions(entries, names):
    for name in names:
        definitions = [kind for symbol, kind, _ in entries if symbol == name]
        # Zig's executable link can localize already-resolved global symbols.
        if len(definitions) != 1 or definitions[0] not in {"T", "t"}:
            raise SystemExit(f"{name} expected one non-weak text definition, got {definitions}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kind", choices=["node", "software", "rcp", "control"])
    parser.add_argument("elf")
    args = parser.parse_args()
    entries = list(symbols(args.elf))
    if args.kind == "software":
        require_text_definitions(entries, (
            "mbedtls_ecp_mul", "mbedtls_sha256_starts", "mbedtls_sha256_update",
            "mbedtls_sha256_finish",
        ))
        unexpected = [
            name for name, _, _ in entries
            if name.startswith(("mbedtls_internal_ecp_", "microzig_test_ecc_"))
            or any(part in name.lower() for part in ("cc310", "crypto_fakes", "hash_lease_fake", ".hal."))
        ]
        if unexpected:
            raise SystemExit(f"software image links hardware symbols: {unexpected}")
        print("software image: Mbed TLS SHA and ECP definitions, no HAL or fake-provider symbols")
        return

    if args.kind != "node":
        unexpected = [name for name, _, _ in entries if name.startswith(TLS_PREFIXES) or name == "mbedtls_sha256"]
        if unexpected:
            raise SystemExit(f"{args.kind} links TLS provider symbols: {unexpected}")
        return

    require_text_definitions(entries, sorted(PUBLIC_ECP))
    private = [(name, size) for name, _, size in entries if name.startswith("microzig_sw_ecp_")]
    if not private:
        raise SystemExit("private ECP software copy is absent")
    print(f"private software ECP: {sum(size for _, size in private)} retained symbol bytes ({len(private)} symbols)")


if __name__ == "__main__":
    main()
