# Test-only exit: keep a0 (R2) and signal completion only on a successful self-check.
_end:
  bstart.std cond, tadd_self_check_failed
  setc.ne a0, zero
  bstart.std fall
  # Store 0x5555 (32 bits) to the test-finisher MMIO address 0x10009000.
  lui 65545, ->u
  lui 5, ->t
  addi t#1, 1365, ->t
  c.swi t#1, [u#1, 0]
  c.bstop
tadd_self_check_failed:
  bstart.std direct, tadd_self_check_failed
  c.bstop
