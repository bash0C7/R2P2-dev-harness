# Judge a BLE event-path QEMU log from the qemu-ble-evq rig
# (firmware-patches/qemu-ble-evq). The rig's injector task logs one
# summary line, the Ruby test app logs each arrival's seq/inject-time/
# receive-time, and the overlay logs FOREIGN_PUSH when the Ruby queue is
# pushed from outside the VM thread. Pass = every injected seq arrived,
# within max_latency_ms, with no foreign push.
#
# judge_flood and judge_flood_explained judge the optional write-flood phase
# of the same rig.
module EvqVerdict
  Result = Struct.new(:pass, :message, :rig_ran, keyword_init: true)

  INJECT_DONE = /inject done n=(\d+)/
  RECV = /recv seq=(\d+) tin=(\d+) t=(\d+)/
  FOREIGN_PUSH = /FOREIGN_PUSH/
  WRITE_A = /write h=0x42 v="A"/
  WRITE_B = /write h=0x42 v="B"/
  FLOOD_DONE = /flood done n=(\d+) rejected=(\d+)/
  FLOOD_RECV = /flood received=(\d+) bytes=(\d+)/
  FLOOD_CRASH = /Fatal error: Out of memory|NoMemoryError|Guru Meditation|abort\(\) was called|Rebooting/
  FLOOD_DROP = /write queue full/
  WLAT = /wlat tin=(\d+) t=(\d+)/

  module_function

  def judge(log, max_latency_ms:, require_wlat: nil)
    total = log[INJECT_DONE, 1]
    received = {}
    log.scan(RECV) { |seq, tin, t| received[seq.to_i] ||= [tin.to_i, t.to_i] }

    problems = []
    problems << "no inject-done line in log" if total.nil?
    problems << "FOREIGN_PUSH detected (queue pushed off the VM thread)" if log.match?(FOREIGN_PUSH)
    problems << "write A never reached Ruby" unless log.match?(WRITE_A)
    problems << "write B never reached Ruby" unless log.match?(WRITE_B)

    if total
      lost = (1..total.to_i).to_a - received.keys
      problems << "lost seq: #{lost.join(',')}" unless lost.empty?
    end

    late = received.filter_map do |seq, (tin, t)|
      latency = t - tin
      "seq=#{seq} #{latency}ms" if latency > max_latency_ms
    end
    problems << "latency > #{max_latency_ms}ms: #{late.join(', ')}" unless late.empty?

    wlat = log.scan(WLAT).map { |tin, t| t.to_i - tin.to_i }
    if require_wlat
      problems << "only #{wlat.size} wlat lines, expected #{require_wlat}" if wlat.size < require_wlat
      slow = wlat.select { |l| l > max_latency_ms }
      problems << "write latency > #{max_latency_ms}ms: #{slow.join(', ')}" unless slow.empty?
    end

    if problems.empty?
      worst = received.values.map { |tin, t| t - tin }.max
      Result.new(pass: true,
                 message: "#{received.size} events delivered, worst latency #{worst}ms <= #{max_latency_ms}ms, " \
                          "no foreign push, writes A and B delivered" \
                          "#{require_wlat ? ", write latency worst #{wlat.max}ms" : ''}")
    else
      Result.new(pass: false, message: problems.join("; "))
    end
  end

  def judge_flood(log, max_rejected: nil, min_rejected: nil)
    problems = []
    crash = log[FLOOD_CRASH]
    problems << "crash pattern matched: #{crash}" if crash
    done_match = FLOOD_DONE.match(log)
    problems << "no flood-done line with rejected count in log" if done_match.nil?
    received = nil
    bytes = nil
    if done_match
      problems << "no flood received= line in log" unless log.match?(FLOOD_RECV)
      sent = done_match[1].to_i
      rejected = done_match[2].to_i
      received, bytes = log.scan(FLOOD_RECV).last
      received = received.to_i
      problems << "accounting: received #{received} + rejected #{rejected} != sent #{sent}" if received + rejected != sent
      problems << "rejected #{rejected} > #{max_rejected}" if max_rejected && rejected > max_rejected
      problems << "rejected #{rejected} < #{min_rejected}: the bound never engaged" if min_rejected && rejected < min_rejected
    end

    if problems.empty?
      drops = log.scan(FLOOD_DROP).size
      Result.new(pass: true,
                 message: "flood received=#{received} bytes=#{bytes} rejected=#{rejected} sent=#{sent}, write-queue-full warnings=#{drops}")
    else
      Result.new(pass: false, message: problems.join("; "))
    end
  end

  WRITE_QUEUE_FULL = /write queue full \(depth=\d+\), dropping; total dropped=(\d+)/

  # Flood whose rejections must be explained by the port's own log: picoruby_nimble_enqueue_write
  # refuses a write for a full queue with one 'write queue full ... total dropped=N' line per
  # refusal, N being a counter that starts at 0 and grows by 1 each time. So the lines of a run
  # read 1, 2, ... n, and n is at least the rejections the injector counted: the injector
  # counts only refused flood writes, while refused probes and earlier writes add lines too.
  # judge_flood still does the crash and accounting checks.
  # The port logs from the injector task while Ruby prints on the same UART, which can
  # push a whole port line into the middle of a Ruby line. Put the Ruby line back together:
  # "[rigapp] wlat<port line>\n tin=1 t=2" becomes "<port line>\n[rigapp] wlat tin=1 t=2".
  def unsplit_port_logs(log)
    log.gsub(/^(\[rigapp\][^\n]*?)([WEI] \(\d+\) prb_ble_evq: [^\n]*\n)([^\n]*\n)/) { "#{$2}#{$1}#{$3}" }
  end

  def judge_flood_explained(log, max_rejected: nil)
    log = unsplit_port_logs(log)
    result = judge_flood(log, max_rejected: max_rejected)
    return result unless result.pass

    rejected = FLOOD_DONE.match(log)[2].to_i
    totals = log.scan(WRITE_QUEUE_FULL).flatten.map(&:to_i)
    problems = []
    problems << "#{rejected} writes rejected and no 'write queue full' line in the log" if rejected.positive? && totals.empty?
    skipped = totals.each_with_index.find { |total, i| total != i + 1 }
    problems << "'write queue full' lines do not count 1..#{totals.size}: line #{skipped[1] + 1} says total dropped=#{skipped[0]}" if skipped
    problems << "last total dropped=#{totals.last.to_i} is below the #{rejected} rejected writes" if totals.size < rejected
    verdict(problems, "#{result.message}, last total dropped=#{totals.last.to_i}")
  end

  def verdict(problems, summary)
    if problems.empty?
      Result.new(pass: true, message: summary, rig_ran: true)
    else
      Result.new(pass: false, message: "#{summary}; FAIL: #{problems.join('; ')}", rig_ran: true)
    end
  end
end
