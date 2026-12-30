"""Print the linked flash/RAM footprint of a Nordic example."""

import argparse
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("name")
    parser.add_argument("elf")
    args = parser.parse_args()
    output = subprocess.check_output(["size", "--format=berkeley", args.elf], text=True)
    text, data, bss, *_ = output.splitlines()[-1].split()
    flash = int(text) + int(data)
    detailed = subprocess.check_output(["size", "--format=sysv", args.elf], text=True)
    sections = {
        row[0]: int(row[1]) for line in detailed.splitlines()
        if len(row := line.split()) == 3 and row[0].startswith(".")
    }
    heap = sections.get(".heap", 0)
    stack = sections.get(".stack", 0)
    static_ram = int(data) + int(bss) - heap - stack
    print(f"{args.name}: flash={flash} bytes static_RAM={static_ram} bytes reserved_heap={heap} bytes")
    if stack:
        print(f"{args.name}: reserved_stack={stack} bytes")
    symbols = subprocess.check_output(["nm", "-S", "--format=posix", args.elf], text=True)
    private = [
        int(row[3], 16) for line in symbols.splitlines()
        if len(row := line.split()) == 4 and row[0].startswith("microzig_sw_ecp_")
    ]
    if private:
        print(f"{args.name}: private software ECP retained symbols={sum(private)} bytes")


if __name__ == "__main__":
    main()
