; RUN: llc -mtriple=linx64v5 -mcpu=janus -enable-all-vector-as-tilereg=true -linxv5-enable-clock-hand-opt=false -filetype=obj %s -o %t
; RUN: llvm-objdump -d --no-show-raw-insn --disassembler-options=no-tile-macros %t | FileCheck %s

; Gate negative probe (M3): this test MUST fail. It verifies that the gate's
; zero-new-failures mechanism names this exact file as a new lit failure.

; CHECK: GATE_NEGATIVE_PROBE_NEVER_MATCHES

define void @f() {
  ret void
}
