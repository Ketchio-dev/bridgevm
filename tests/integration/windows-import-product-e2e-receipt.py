#!/usr/bin/env python3
"""Deterministic semantic checks for the installed-disk import receipt."""
from __future__ import annotations
from windows_import_receipt_fixtures import VERIFIER, receipt

VERIFIER.validate(receipt(), expected_commit="b" * 40)
bad = receipt(); bad["claim_eligible"] = True
try: VERIFIER.validate(bad)
except VERIFIER.ReceiptError: pass
else: raise AssertionError("one journey granted combined A9 eligibility")
bad = receipt(); bad["source_disk_sha256"] = "absent"
try: VERIFIER.validate(bad)
except VERIFIER.ReceiptError: pass
else: raise AssertionError("missing authenticated source retained pass=true")
bad = receipt(); bad[VERIFIER.STAGE_FIELDS[5]] = 0; bad[VERIFIER.STAGE_FIELDS[6]] = 1
try: VERIFIER.validate(bad)
except VERIFIER.ReceiptError: pass
else: raise AssertionError("out-of-order stages were accepted")
print("PASS: installed-disk import receipt semantics")
