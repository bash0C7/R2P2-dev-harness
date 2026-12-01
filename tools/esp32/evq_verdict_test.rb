require_relative "evq_verdict"

log = <<~LOG
  [rigapp] write h=0x42 v="A"
  [rigapp] write h=0x42 v="B"
  [rigapp] recv seq=1 tin=1000 t=1004
  [rig] inject done n=1
LOG
r = EvqVerdict.judge(log, max_latency_ms: 50)
raise "expect pass, got: #{r.message}" unless r.pass

log2 = <<~LOG
  [rigapp] write h=0x42 v="B"
  [rigapp] recv seq=1 tin=1000 t=1900
  [rig] inject done n=1
LOG
raise "expect fail (latency)" if EvqVerdict.judge(log2, max_latency_ms: 50).pass

log3 = log + "[rig] FOREIGN_PUSH BLE_push_event\n"
raise "expect fail (foreign push)" if EvqVerdict.judge(log3, max_latency_ms: 50).pass

log4 = "[rigapp] write h=0x42 v=\"B\"\n[rig] inject done n=1\n"
raise "expect fail (lost)" if EvqVerdict.judge(log4, max_latency_ms: 50).pass

log5 = "[rigapp] write h=0x42 v=\"B\"\n[rigapp] recv seq=1 tin=1000 t=1004\n"
raise "expect fail (no inject-done line)" if EvqVerdict.judge(log5, max_latency_ms: 50).pass

clipped_prefix_log = <<~LOG
  write h=0x42 v="A"
  write h=0x42 v="B"
  recv seq=1 tin=1000 t=1004
  rig] inject done n=1
LOG
clipped_result = EvqVerdict.judge(clipped_prefix_log, max_latency_ms: 50)
raise "expect pass with clipped prefixes, got: #{clipped_result.message}" unless clipped_result.pass

flood_pass_log = <<~LOG
  [rigapp] flood received=50 bytes=6400
  [rig] flood done n=500 rejected=0
  [rigapp] flood received=500 bytes=64000
LOG
flood_pass = EvqVerdict.judge_flood(flood_pass_log)
raise "expect flood pass, got: #{flood_pass.message}" unless flood_pass.pass
raise "expect flood message to report counts" unless flood_pass.message.include?("received=500") && flood_pass.message.include?("bytes=64000")

flood_crash_log = <<~LOG
  [rigapp] flood received=50 bytes=6400
  Fatal error: Out of memory.
  Rebooting...
LOG
raise "expect flood fail (crash)" if EvqVerdict.judge_flood(flood_crash_log).pass

flood_no_done_log = "[rigapp] flood received=50 bytes=6400\n"
raise "expect flood fail (no flood-done line)" if EvqVerdict.judge_flood(flood_no_done_log).pass

flood_no_recv_after_log = <<~LOG
  [rigapp] flood received=50 bytes=6400
  [rig] flood done n=500
LOG
raise "expect flood fail (no received after done)" if EvqVerdict.judge_flood(flood_no_recv_after_log).pass

flood_drop_log = <<~LOG
  write queue full (depth=32), dropping; total dropped=3
  [rig] flood done n=500 rejected=0
  [rigapp] flood received=500 bytes=64000
LOG
flood_drop_result = EvqVerdict.judge_flood(flood_drop_log)
raise "expect flood pass with drops, got: #{flood_drop_result.message}" unless flood_drop_result.pass
raise "expect drop warnings reported" unless flood_drop_result.message.include?("write-queue-full warnings=1")

flood_clipped_log = <<~LOG
  rigapp] flood received=50 bytes=6400
  rig] flood done n=500 rejected=0
  rigapp] flood received=500 bytes=64000
LOG
flood_clipped_result = EvqVerdict.judge_flood(flood_clipped_log)
raise "expect flood pass with clipped prefixes, got: #{flood_clipped_result.message}" unless flood_clipped_result.pass

flood_acct_log = <<~LOG
  write queue full (depth=32), dropping; total dropped=1
  [rig] flood done n=500 rejected=452
  [rigapp] flood received=48 bytes=6144
LOG
r = EvqVerdict.judge_flood(flood_acct_log)
raise "expect flood pass (48 + 452 == 500), got: #{r.message}" unless r.pass
raise "expect rejected in message" unless r.message.include?("rejected=452")

flood_acct_bad_log = <<~LOG
  [rig] flood done n=500 rejected=10
  [rigapp] flood received=400 bytes=51200
LOG
raise "expect flood fail (400 + 10 != 500)" if EvqVerdict.judge_flood(flood_acct_bad_log).pass

flood_paced_log = <<~LOG
  [rig] flood done n=500 rejected=0
  [rigapp] flood received=500 bytes=64000
LOG
raise "expect paced pass" unless EvqVerdict.judge_flood(flood_paced_log, max_rejected: 0).pass
raise "expect paced fail when rejected > max" if EvqVerdict.judge_flood(flood_acct_log, max_rejected: 0).pass

raise "expect hb pass: 452 rejected satisfies min_rejected 1" unless EvqVerdict.judge_flood(flood_acct_log, min_rejected: 1).pass
raise "expect hb fail: nothing rejected means the bound never engaged" if EvqVerdict.judge_flood(flood_paced_log, min_rejected: 1).pass

wlat_base_log = <<~LOG
  [rigapp] write h=0x42 v="A"
  [rigapp] write h=0x42 v="B"
  [rigapp] recv seq=1 tin=1000 t=1004
  [rig] inject done n=1
LOG
wlat_log = wlat_base_log + "[rigapp] wlat tin=5000 t=5012\n" * 20
raise "expect pass with 20 wlat lines" unless EvqVerdict.judge(wlat_log, max_latency_ms: 50, require_wlat: 20).pass
wlat_slow = wlat_base_log + "[rigapp] wlat tin=5000 t=5012\n" * 19 + "[rigapp] wlat tin=6000 t=6900\n"
raise "expect fail: slow wlat" if EvqVerdict.judge(wlat_slow, max_latency_ms: 50, require_wlat: 20).pass
raise "expect fail: too few wlat" if EvqVerdict.judge(wlat_base_log, max_latency_ms: 50, require_wlat: 20).pass

flood_early_last_log = <<~LOG
  [rigapp] flood received=450 bytes=57600
  [rigapp] flood received=500 bytes=64000
  [rig] flood done n=500 rejected=0
LOG
early = EvqVerdict.judge_flood(flood_early_last_log, max_rejected: 0)
raise "expect pass when the consumer finished before the done line, got: #{early.message}" unless early.pass

flood_short_log = <<~LOG
  [rigapp] flood received=450 bytes=57600
  [rig] flood done n=500 rejected=0
LOG
raise "expect fail: 450 + 0 != 500" if EvqVerdict.judge_flood(flood_short_log).pass

def full_line(total)
  "W (#{22000 + total}) prb_ble_evq: write queue full (depth=16), dropping; total dropped=#{total}\n"
end
cont_ok = "[rig] flood done n=500 rejected=0\n[rigapp] flood received=500 bytes=64000\n"
raise "expect explained pass with nothing rejected" unless EvqVerdict.judge_flood_explained(cont_ok).pass
raise "expect explained pass: a refused probe logs a line while no flood write was rejected" unless EvqVerdict.judge_flood_explained(full_line(1) + cont_ok).pass
cont_rej = (1..12).map { |n| full_line(n) }.join + "[rig] flood done n=500 rejected=12\n[rigapp] flood received=488 bytes=62464\n"
r = EvqVerdict.judge_flood_explained(cont_rej)
raise "expect explained pass: 12 rejections with lines 1..12, got: #{r.message}" unless r.pass
raise "expect the last total in the message" unless r.message.include?("last total dropped=12")
more = (1..15).map { |n| full_line(n) }.join + "[rig] flood done n=500 rejected=12\n[rigapp] flood received=488 bytes=62464\n"
raise "expect explained pass: lines for refused probes beyond the 12 flood rejections" unless EvqVerdict.judge_flood_explained(more).pass
no_lines = "[rig] flood done n=500 rejected=12\n[rigapp] flood received=488 bytes=62464\n"
raise "expect explained fail: rejections without a line" if EvqVerdict.judge_flood_explained(no_lines).pass
few = (1..5).map { |n| full_line(n) }.join + no_lines
raise "expect explained fail: 5 lines for 12 rejections" if EvqVerdict.judge_flood_explained(few).pass
gap = (1..12).map { |n| full_line(n == 8 ? 9 : n) }.join + no_lines
raise "expect explained fail: the counter skips 8" if EvqVerdict.judge_flood_explained(gap).pass
dup = (1..12).map { |n| full_line(n == 8 ? 7 : n) }.join + no_lines
raise "expect explained fail: the counter repeats 7" if EvqVerdict.judge_flood_explained(dup).pass
raise "expect explained fail: accounting" if EvqVerdict.judge_flood_explained(cont_rej.sub("488", "480")).pass
raise "expect explained fail: max_rejected" if EvqVerdict.judge_flood_explained(cont_rej, max_rejected: 0).pass

port_line = full_line(1).chomp
split_log = "[rig] flood done n=500 rejected=1\n[rigapp] flood receivedW (1500) prb_ble_evq: #{port_line.sub(/\AW \(\d+\) prb_ble_evq: /, '')}\n=499 bytes=63872\n"
raise "expect the fixture to contain the split" unless split_log.include?("receivedW (1500)")
raise "expect explained pass with a port line inside a Ruby line, got: #{EvqVerdict.judge_flood_explained(split_log).message}" unless EvqVerdict.judge_flood_explained(split_log).pass

puts "evq_verdict_test OK"
