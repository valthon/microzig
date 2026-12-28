"""Host checks for stack_depth.py on made-up listings. They run without a toolchain."""

import unittest

import stack_depth as sd

LISTING = """
42000000 <root>:
42000000:      	addi	sp, sp, -0x40
42000002:      	auipc	ra, 0x0
42000006:      	jalr	0xfe(ra) <.Ldebug_info0+0x10>
4200000a:      	jalr	0x1f6(ra) <shallow>
4200000e:      	jalr	s4
42000010:      	ret

42000100 <deep>:
42000100:      	addi	sp, sp, -0x7f0
42000104:      	addi	sp, sp, -0x10
42000108:      	ret

42000200 <shallow>:
42000200:      	addi	sp, sp, -0x20
42000204:      	ret

42000300 <callback>:
42000300:      	addi	sp, sp, -0x900
42000304:      	ret
"""


def run(text, roots, **options):
    functions = sd.parse(text)
    sd.resolve(functions)
    indirect = options.pop("indirect", {})
    out = {}
    for root in roots:
        problems = []
        skipped = set()
        result = sd.depth(functions, indirect, root, [], problems, frozenset(options.get("exclude", ())), skipped,
                          frozenset(options.get("switch", ())))
        out[root] = (result, problems, skipped)
    return out


class StackDepth(unittest.TestCase):
    def test_an_auipc_pair_reaches_its_computed_target_and_frames_add_up(self):
        result, problems, _ = run(LISTING, ["root"], indirect={"root": ["shallow"]})["root"]
        self.assertEqual(problems, [])
        self.assertEqual(result[0], 0x40 + 0x800)
        self.assertEqual([n for n, _, _ in result[1]], ["root", "deep"])
        self.assertEqual(result[1][1][2], 2)  # two adjustments

    def test_an_indirect_call_follows_only_the_named_targets(self):
        result, problems, _ = run(LISTING, ["root"])["root"]
        self.assertIsNone(result)
        self.assertTrue(any("indirect call in root" in p for p in problems))
        result, _, _ = run(LISTING, ["root"], indirect={"root": ["callback"]})["root"]
        self.assertEqual(result[0], 0x40 + 0x900)

    def test_an_auipc_pair_to_no_function_has_no_bound(self):
        text = LISTING.replace("jalr\t0xfe(ra)", "jalr\t0xf0(ra)")
        result, problems, _ = run(text, ["root"], indirect={"root": []})["root"]
        self.assertIsNone(result)
        self.assertTrue(any("no function starts there" in p for p in problems))

    def test_an_auipc_two_instructions_back_is_not_paired(self):
        text = LISTING.replace("42000006:      \tjalr\t0xfe(ra) <.Ldebug_info0+0x10>",
                               "42000004:      \tli\ta0, 0x0\n42000006:      \tjalr\t0xfe(ra) <.Ldebug_info0+0x10>")
        result, problems, _ = run(text, ["root"], indirect={"root": []})["root"]
        self.assertIsNone(result)
        self.assertTrue(any("call with no function in root" in p for p in problems))

    def test_an_excluded_function_counts_nothing_and_is_named(self):
        result, _, skipped = run(LISTING, ["root"], indirect={"root": []}, exclude=["deep"])["root"]
        self.assertEqual(result[0], 0x40 + 0x20)
        self.assertEqual(skipped, {"deep"})

    def test_a_load_of_sp_has_no_bound_unless_it_is_a_named_switch(self):
        text = LISTING.replace("42000204:      \tret", "42000202:      \tlw\tsp, 0x4(a1)\n42000204:      \tjr\ta2")
        result, problems, _ = run(text, ["shallow"])["shallow"]
        self.assertIsNone(result)
        self.assertTrue(any("sp write in shallow" in p for p in problems))
        result, problems, _ = run(text, ["shallow"], indirect={"shallow": []}, switch=["shallow"])["shallow"]
        self.assertEqual(problems, [])
        self.assertEqual(result[0], 0x20)

    def test_a_store_of_sp_is_not_a_write_and_a_raise_is_not_a_frame(self):
        text = LISTING.replace("42000204:      \tret",
                               "42000202:      \tsw\tsp, 0x4(a0)\n42000203:      \taddi\tsp, sp, 0x20\n42000204:      \tret")
        result, problems, _ = run(text, ["shallow"])["shallow"]
        self.assertEqual(problems, [])
        self.assertEqual(result[0], 0x20)

    def test_a_direct_jump_with_no_symbol_has_no_bound(self):
        for mnemonic in ("jal", "j"):
            text = LISTING.replace("42000204:      \tret",
                                   f"42000202:      \t{mnemonic}\t0x43000000\n42000204:      \tret")
            result, problems, _ = run(text, ["shallow"])["shallow"]
            self.assertIsNone(result, mnemonic)
            self.assertTrue(any("call with no function in shallow" in p and "no symbol" in p for p in problems),
                            problems)

    def test_only_a_jump_to_ra_with_no_link_is_a_return(self):
        for spelling in ("jalr\tra, 0x0(a5)", "jalr\tra, a5, 0x0", "jalr\ta5", "jalr\tra", "jalr\t0x0(ra)",
                         "jalr\tzero, 0x4(ra)", "jr\t0x4(ra)"):
            text = LISTING.replace("42000204:      \tret", f"42000204:      \t{spelling}")
            result, problems, _ = run(text, ["shallow"])["shallow"]
            self.assertIsNone(result, spelling)
            self.assertTrue(any("indirect call in shallow" in p for p in problems), spelling)
        for spelling in ("ret", "jr\tra", "jalr\tzero, 0x0(ra)", "jalr\tzero, ra, 0x0", "jr\t0x0(ra)"):
            text = LISTING.replace("42000204:      \tret", f"42000204:      \t{spelling}")
            result, problems, _ = run(text, ["shallow"])["shallow"]
            self.assertEqual(problems, [], spelling)
            self.assertEqual(result[0], 0x20, spelling)

    def test_a_non_alias_jalr_pairs_with_its_auipc(self):
        text = LISTING.replace("jalr\t0xfe(ra) <.Ldebug_info0+0x10>", "jalr\tra, 0xfe(ra)")
        result, problems, _ = run(text, ["root"], indirect={"root": ["shallow"]})["root"]
        self.assertEqual(problems, [])
        self.assertEqual(result[0], 0x40 + 0x800)

    def test_recursion_has_no_bound(self):
        text = LISTING.replace("42000204:      \tret", "42000202:      \tjal\t0x42000000 <root>\n42000204:      \tret")
        result, problems, _ = run(text, ["root"], indirect={"root": []})["root"]
        self.assertIsNone(result)
        self.assertTrue(any(p.startswith("recursion") for p in problems))


if __name__ == "__main__":
    unittest.main()
