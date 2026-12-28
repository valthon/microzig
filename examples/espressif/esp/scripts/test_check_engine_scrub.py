"""Host checks for check_engine_scrub.py on made-up listings. They run without a toolchain."""

import unittest

import check_engine_scrub as scrub


def listing(scrub_frame=0x200, engine_frame=0x50, engine_body="", scrub_body=""):
    return f"""
42000000 <hal.ecc.multiply_blinded>:
42000000:      	addi	sp, sp, -0x60
42000004:      	jalr	0x10(ra) <blinded.draw>
42000008:      	jalr	0x20(ra) <hal.ecc.BlindedEngine.multiply>
4200000c:      	jalr	0x30(ra) <hal.ecc.scrub_engine_stack>
42000010:      	j	0x42000004 <hal.ecc.multiply_blinded+0x4>
42000014:      	ret

42000100 <blinded.draw>:
42000100:      	addi	sp, sp, -0x400
42000104:      	jalr	s4

42000200 <hal.ecc.BlindedEngine.multiply>:
42000200:      	addi	sp, sp, -0x10
42000204:      	jalr	0x10(ra) <hal.ecc.run>
42000208:      	ret

42000300 <hal.ecc.run>:
42000300:      	addi	sp, sp, -{engine_frame:#x}
{engine_body}
42000304:      	ret

42000400 <hal.ecc.scrub_engine_stack>:
42000400:      	addi	sp, sp, -{scrub_frame:#x}
{scrub_body}
42000404:      	bnez	a1, 0x42000400 <hal.ecc.scrub_engine_stack>
42000408:      	ret
"""


def inlined_run_not(run_frame=0x100, engine_frame=0x400, between=""):
    """`Blinded(Engine).run` left out of line: the engine calls are made from its frame. With
    `between`, a function outside both modules sits between `run` and the engine adapter."""
    run_call = f"<{between}>" if between else "<hal.ecc.BlindedEngine.multiply>"
    middle = f"""
42000180 <{between}>:
42000180:      	addi	sp, sp, -0x20
42000184:      	jalr	0x10(ra) <hal.ecc.BlindedEngine.multiply>
42000188:      	ret
""" if between else ""
    return f"""
42000000 <hal.ecc.multiply_blinded>:
42000000:      	addi	sp, sp, -0x60
42000008:      	jalr	0x20(ra) <blinded.Blinded(hal.ecc.BlindedEngine).run>
4200000c:      	jalr	0x30(ra) <hal.ecc.scrub_engine_stack>
42000014:      	ret

42000100 <blinded.Blinded(hal.ecc.BlindedEngine).run>:
42000100:      	addi	sp, sp, -{run_frame:#x}
42000104:      	jalr	0x10(ra) <blinded.scrub_stack>
42000108:      	jalr	0x10(ra) <blinded.draw>
4200010c:      	jalr	0x10(ra) {run_call}
42000110:      	ret
{middle}
42000140 <blinded.scrub_stack>:
42000140:      	addi	sp, sp, -0x600
42000144:      	ret

42000160 <blinded.draw>:
42000160:      	addi	sp, sp, -0x400
42000164:      	jalr	s4
42000168:      	ret

42000200 <hal.ecc.BlindedEngine.multiply>:
42000200:      	addi	sp, sp, -0x10
42000204:      	jalr	0x10(ra) <hal.ecc.run>
42000208:      	ret

42000300 <hal.ecc.run>:
42000300:      	addi	sp, sp, -{engine_frame:#x}
42000304:      	ret

42000400 <hal.ecc.scrub_engine_stack>:
42000400:      	addi	sp, sp, -0x200
42000408:      	ret
"""


class CheckTest(unittest.TestCase):
    def run_check(self, text):
        return scrub.check(scrub.parse(text), 512)

    def test_a_shallow_chain_passes_and_p256_ct_is_not_counted(self):
        failures, lines = self.run_check(listing())
        self.assertEqual(failures, [])
        self.assertIn("deepest_bytes=96 via=hal.ecc.BlindedEngine.multiply", lines[0])

    def test_a_chain_deeper_than_the_scrub_fails(self):
        failures, _ = self.run_check(listing(engine_frame=0x200))
        self.assertTrue(any("past the scrub's 512" in f for f in failures))

    def test_a_scrub_of_another_size_or_with_calls_fails(self):
        failures, _ = self.run_check(listing(scrub_frame=0x100))
        self.assertTrue(any("frame is 256 bytes" in f for f in failures))
        failures, _ = self.run_check(listing(scrub_body="42000402:      \tjalr\t0x10(ra) <hal.ecc.run>"))
        self.assertTrue(any("not a leaf" in f for f in failures))

    def test_an_indirect_or_unnamed_call_in_the_chain_fails(self):
        failures, _ = self.run_check(listing(engine_body="42000302:      \tjalr\ta5"))
        self.assertTrue(any("indirect call in hal.ecc.run" in f for f in failures))
        failures, _ = self.run_check(listing(engine_body="42000302:      \tjalr\t-0x3ce(ra) <.Ldebug_info0+0x3fb3fb73>"))
        self.assertTrue(any("no symbol in hal.ecc.run" in f for f in failures))

    def test_engine_calls_under_an_out_of_line_blinded_run_count_its_frame(self):
        # The review's probe: run frame 0x100, hal.ecc.run 0x400, 1296 bytes below the caller.
        failures, lines = self.run_check(inlined_run_not())
        self.assertIn("engine_chains=1 deepest_bytes=1296 via=blinded.Blinded(hal.ecc.BlindedEngine).run"
                      " -> hal.ecc.BlindedEngine.multiply", lines[0])
        self.assertTrue(any("reaches 1296 bytes, past the scrub's 512" in f for f in failures))
        # The same chain inside the scrub passes; the blinded draw's RNG pointer is not followed.
        failures, lines = self.run_check(inlined_run_not(run_frame=0x40, engine_frame=0x100))
        self.assertEqual(failures, [])
        self.assertIn("deepest_bytes=336", lines[0])

    def test_a_function_between_blinded_and_the_engine_counts_too(self):
        failures, lines = self.run_check(inlined_run_not(run_frame=0x40, engine_frame=0x100, between="helper.forward"))
        self.assertIn("deepest_bytes=368 via=blinded.Blinded(hal.ecc.BlindedEngine).run -> helper.forward"
                      " -> hal.ecc.BlindedEngine.multiply", lines[0])
        self.assertEqual(failures, [])

    def test_the_line_counts_chains_not_distinct_engine_callees(self):
        # One engine function, reached directly and through blinded.draw: two chains.
        text = listing().replace("\tjalr\ts4", "\tjalr\t0x10(ra) <hal.ecc.BlindedEngine.multiply>")
        failures, lines = self.run_check(text)
        self.assertIn("engine_chains=2 deepest_bytes=1120 via=blinded.draw -> hal.ecc.BlindedEngine.multiply", lines[0])
        self.assertTrue(any("reaches 1120 bytes" in f for f in failures))

    def test_a_caller_that_reaches_no_engine_call_fails(self):
        text = listing().replace("<hal.ecc.BlindedEngine.multiply>", "<other.multiply>")
        failures, lines = self.run_check(text)
        self.assertIn("engine_chains=0", lines[0])
        self.assertTrue(any("reaches no engine call" in f for f in failures))

    def test_an_unnamed_call_or_recursion_on_a_blinded_path_fails(self):
        text = inlined_run_not().replace("\tjalr\ts4", "\tjalr\t-0x3ce(ra) <.Lct.mul+0x10>")
        failures, _ = self.run_check(text)
        self.assertTrue(any("no symbol in blinded.draw" in f for f in failures))
        text = inlined_run_not().replace("\tjalr\ts4", "\tjalr\t0x10(ra) <blinded.Blinded(hal.ecc.BlindedEngine).run>")
        failures, _ = self.run_check(text)
        self.assertTrue(any("recursion" in f for f in failures))

    def test_recursion_and_a_missing_scrub_fail(self):
        failures, _ = self.run_check(listing(engine_body="42000302:      \tjalr\t0x10(ra) <hal.ecc.BlindedEngine.multiply>"))
        self.assertTrue(any("recursion" in f for f in failures))
        failures, _ = self.run_check(listing().replace("hal.ecc.scrub_engine_stack", "hal.ecc.other"))
        self.assertTrue(any("is not in the image" in f for f in failures))


if __name__ == "__main__":
    unittest.main()
