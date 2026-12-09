import os
import unittest
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
ENTRYPOINT = ROOT / "entrypoint.sh"
START = "cat << 'EOF' > /tmp/router.py\n"
END = "\nEOF\n"


def load_router_namespace():
    source = ENTRYPOINT.read_text(encoding="utf-8")
    router_source = source.split(START, 1)[1].split(END, 1)[0]
    namespace = {"__name__": "router_test"}
    exec(compile(router_source, "router.py", "exec"), namespace)
    return namespace


class TokenLimitTests(unittest.TestCase):
    def test_default_is_five_million(self):
        with patch.dict(os.environ, {}, clear=True):
            namespace = load_router_namespace()
        self.assertEqual(namespace["MAX_TOKENS_PER_DAY"], 5_000_000)

    def test_deployment_setting_accepts_common_formats(self):
        namespace = load_router_namespace()
        parse = namespace["parse_token_limit"]
        self.assertEqual(parse("5M"), 5_000_000)
        self.assertEqual(parse("1.5M"), 1_500_000)
        self.assertEqual(parse("2,500,000"), 2_500_000)
        self.assertEqual(parse("750K"), 750_000)

    def test_environment_overrides_default(self):
        with patch.dict(os.environ, {"MAX_TOKENS_PER_DAY": "7M"}):
            namespace = load_router_namespace()
        self.assertEqual(namespace["MAX_TOKENS_PER_DAY"], 7_000_000)

    def test_invalid_limit_fails_explicitly(self):
        parse = load_router_namespace()["parse_token_limit"]
        for value in ("0", "-1", "1.5", "five"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                parse(value)


if __name__ == "__main__":
    unittest.main()
