#!/bin/sh
# python3/test.sh — runs on the Solaris 7 VM after pkgadd of SSTpy3.
# Exit 0 = pass; non-zero = fail.

set -e
SST_PREFIX="${SST_PREFIX:-/opt/sst}"
PYTHON=${SST_PREFIX}/bin/python3

[ -x "$PYTHON" ] || { echo "FAIL: $PYTHON not executable"; exit 1; }
file "$PYTHON" | grep -qi sparc \
    || { echo "FAIL: $PYTHON is not SPARC ELF: $(file $PYTHON)"; exit 1; }

$PYTHON --version

# Exercise enough of the interpreter + stdlib to catch common cross-
# compile regressions: arithmetic, string manipulation, list/dict
# ops, os/sys modules, json parsing, and a regex match.
$PYTHON <<'PY'
import sys
import os
import json
import re

# Arithmetic (exercises the interpreter loop)
assert 2 + 3 * 4 == 14
assert 10 ** 6 == 1000000

# Strings
s = "hello world"
assert s.upper() == "HELLO WORLD"
assert s.replace("world", "python") == "hello python"
assert s.split() == ["hello", "world"]

# Lists and dicts
nums = [1, 2, 3, 4, 5]
assert sum(nums) == 15
assert sorted(nums, reverse=True) == [5, 4, 3, 2, 1]

d = {"a": 1, "b": 2, "c": 3}
assert sum(d.values()) == 6
assert list(d.keys()) == ["a", "b", "c"]

# sys module
assert sys.version_info.major == 3
assert sys.platform.startswith("sunos")  # Solaris reports sunos5

# os module
assert os.path.exists("/tmp")
assert os.getpid() > 0

# json (native C-extension module)
data = {"key": "value", "nums": [1, 2, 3]}
encoded = json.dumps(data)
decoded = json.loads(encoded)
assert decoded == data

# re (regex engine)
m = re.match(r"(\w+) (\w+)", "hello world")
assert m is not None
assert m.group(1) == "hello"
assert m.group(2) == "world"

print("python3 interpreter + stdlib smoke check passed")
PY

echo "PASS: python3 smoke test"
