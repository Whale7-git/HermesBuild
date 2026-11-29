"""Keep operational chat copy about user outcomes instead of internals."""

from pathlib import Path
import re
import unittest


SOURCE_DIR = Path(__file__).resolve().parents[2] / "Sources" / "HermesShell"
PRODUCT_IMPLEMENTED = (SOURCE_DIR / "MessageOutbox.swift").is_file()

# These screens intentionally expose implementation diagnostics and are not
# part of the ordinary chat/setup/recovery copy surface.
DIAGNOSTIC_ONLY_FILES = {
    "ChatPerformanceRecorder.swift",
    "ChatPerformanceView.swift",
}

FORBIDDEN_INTERNAL_COPY = (
    "API_SERVER_KEY",
    "运行恢复记录",
    "持久任务状态",
    "兼容恢复方式",
    "运行标识",
    "受保护恢复文件",
    "未结算提交证据",
    "历史缓存正常",
    "核对",
    "锁定",
    "终态",
    "历史分页",
    "快照",
    "WebUI",
    "原 Run",
    "后台任务",
)

STRING_LITERAL = re.compile(r'"(?P<value>(?:\\.|[^"\\])*)"')


def code_before_line_comment(line: str) -> str:
    """Remove a Swift line comment without mistaking URL slashes for one."""
    in_string = False
    escaped = False
    index = 0
    while index < len(line) - 1:
        character = line[index]
        if in_string:
            if escaped:
                escaped = False
            elif character == "\\":
                escaped = True
            elif character == '"':
                in_string = False
        else:
            if character == '"':
                in_string = True
            elif line[index:index + 2] == "//":
                return line[:index]
        index += 1
    return line


class UserCopyContractTests(unittest.TestCase):
    @unittest.skipUnless(PRODUCT_IMPLEMENTED, "product Outbox pending")
    def test_operational_strings_do_not_expose_internal_terms(self):
        violations = []
        for path in sorted(SOURCE_DIR.glob("*.swift")):
            if path.name in DIAGNOSTIC_ONLY_FILES:
                continue
            for line_number, raw_line in enumerate(
                    path.read_text(encoding="utf-8").splitlines(), 1):
                line = code_before_line_comment(raw_line)
                for match in STRING_LITERAL.finditer(line):
                    value = match.group("value")
                    for term in FORBIDDEN_INTERNAL_COPY:
                        if term in value:
                            violations.append(
                                f"{path.name}:{line_number}: {term!r} in {value!r}")
        self.assertEqual(violations, [], "\n".join(violations))

    @unittest.skipUnless(PRODUCT_IMPLEMENTED, "product Outbox pending")
    def test_queue_actions_and_critical_context_copy_remain_adaptive(self):
        queue_source = (SOURCE_DIR / "ChatQueueManager.swift").read_text(
            encoding="utf-8")
        self.assertIn("ViewThatFits(in: .horizontal)", queue_source)
        self.assertGreaterEqual(
            queue_source.count(".frame(minHeight: 44, alignment: .leading)"),
            3,
            "each queue action must keep a 44pt touch target")

        composer_source = (SOURCE_DIR / "ChatComposer.swift").read_text(
            encoding="utf-8")
        self.assertIn(
            ".lineLimit(pressure.severity == .critical ? nil : 1)",
            composer_source)
        self.assertIn(
            ".fixedSize(horizontal: false, vertical: pressure.severity == .critical)",
            composer_source)


if __name__ == "__main__":
    unittest.main()
