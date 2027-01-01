import unittest

from stage_shift_binding_probe import PREFIX, REQUIRED, check_elf, check_symbols


class ShiftProbeStagingTests(unittest.TestCase):
    def test_elf_header_requires_aarch64_shared_object(self):
        header = bytearray(64)
        header[:6] = b"\x7fELF\x02\x01"
        header[16:18] = (3).to_bytes(2, "little")
        header[18:20] = (183).to_bytes(2, "little")
        check_elf(header)
        for index, value in ((4, 1), (5, 2), (16, 2), (18, 62)):
            invalid = header.copy()
            invalid[index] = value
            with self.subTest(index=index), self.assertRaises(ValueError):
                check_elf(invalid)
        with self.assertRaises(ValueError):
            check_elf(header[:20])

    def test_probe_requires_exact_exports_not_ordinary_binder(self):
        symbols = "\n".join(f"0000000000000001 T {symbol}" for symbol in sorted(REQUIRED))
        check_symbols(symbols + "\n0000000000000002 T existing_core_symbol")
        ordinary = "\n".join(f"0000000000000001 T {symbol}" for symbol in sorted(REQUIRED - {PREFIX + "probeBinding"}))
        with self.assertRaises(ValueError):
            check_symbols(ordinary)
        with self.assertRaises(ValueError):
            check_symbols(symbols + "\n0000000000000003 T " + PREFIX + "unexpected")


if __name__ == "__main__":
    unittest.main()
