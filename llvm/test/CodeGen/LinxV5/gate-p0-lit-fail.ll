; RUN: llc -mtriple=linx64v5-unknown-linux-musl < %s | FileCheck %s
; CHECK: GATE_P0_INTENTIONALLY_MISSING

define void @gate_p0_probe() {
  ret void
}
