/*
 * QEMU BLE event-path rig for picoruby PR #427.
 *
 * Compiled only when PICORUBY_QEMU_EVQ_RIG is defined (see
 * r2p2-esp32.patch). A FreeRTOS task stands in for the NimBLE host
 * task and injects synthetic GAP events into picoruby-ble's ring
 * buffer; tools/esp32/evq_verdict.rb judges the resulting log.
 *
 * Log tokens (exact format matters — the verdict greps them):
 *   [rig] inject done n=<n>       all events inserted (Ruby logs seq/tin/t)
 *   [rig] FOREIGN_PUSH <who>      Ruby queue touched off the VM thread
 *
 * Two phases:
 *   phase 1: seq 1..20  every 500 ms — latency + FOREIGN_PUSH evidence
 *   phase 2: seq 21..60 every 10 ms  — ring overflow (EVQ_DEPTH=32)
 *            evidence: pre-fix, a 1 Hz heartbeat-paced drain cannot keep
 *            up, so the ring drops the oldest events (lost seqs)
 */
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "esp_timer.h"

#ifdef PICORUBY_QEMU_EVQ_OLD_PORT
/* port at 7529064b: void, with the advertising-report coalescing flag */
extern void picoruby_nimble_enqueue_event(const uint8_t *pkt, uint16_t len, bool coalesce_adv);
static int
rig_enqueue(const uint8_t *pkt, uint16_t len)
{
  picoruby_nimble_enqueue_event(pkt, len, false);
  return 0;
}
#elif defined(PICORUBY_QEMU_EVQ_VOID_PORT)
/* port on the PR-head fixes: void, two arguments */
extern void picoruby_nimble_enqueue_event(const uint8_t *pkt, uint16_t len);
static int
rig_enqueue(const uint8_t *pkt, uint16_t len)
{
  picoruby_nimble_enqueue_event(pkt, len);
  return 0;
}
#else
extern int picoruby_nimble_enqueue_event(const uint8_t *pkt, uint16_t len);
static int
rig_enqueue(const uint8_t *pkt, uint16_t len)
{
  return picoruby_nimble_enqueue_event(pkt, len);
}
#endif
extern void rig_stub_install_npl(void);
/* absent from the ports that predate the advertising callout */
extern void picoruby_ble_peripheral_rearm_init(void) __attribute__((weak));
#ifdef PICORUBY_QEMU_EVQ_VOID_PORT
/* that port keeps the connection a write came from with the write */
extern int picoruby_nimble_enqueue_write(uint16_t conn, uint16_t ruby_handle, const uint8_t *data, uint16_t len);
#define rig_enqueue_write(h, d, l) picoruby_nimble_enqueue_write(0, (h), (d), (l))
#else
extern int picoruby_nimble_enqueue_write(uint16_t ruby_handle, const uint8_t *data, uint16_t len);
#define rig_enqueue_write(h, d, l) picoruby_nimble_enqueue_write((h), (d), (l))
#endif
/* absent from the ports that do not keep a row per write handle */
extern int picoruby_nimble_set_write_handles(const uint16_t *handles, size_t count) __attribute__((weak));

#define RIG_TASK_STACK 4096

#ifdef PICORUBY_QEMU_EVQ_FLOOD
#define FLOOD_HANDLE 0x43
#define FLOOD_PAYLOAD_LEN 128
#define FLOOD_COUNT 500
#define FLOOD_PROBE_EVERY 10
#define WLAT_HANDLE 0x44
#ifndef FLOOD_SPACING_MS
#define FLOOD_SPACING_MS 2
#endif
#endif

static TaskHandle_t rig_vm_task = NULL;
static volatile bool rig_power_on = false;

/* Called from BLE_init (VM thread) via the patched picoruby_nimble_start. */
static void
rig_record_vm_task(void)
{
  rig_vm_task = xTaskGetCurrentTaskHandle();
}

/* Patched into BLE_push_event / BLE_heartbeat (both VMs). */
void
rig_check_vm_thread(const char *who)
{
  if (rig_vm_task != NULL && xTaskGetCurrentTaskHandle() != rig_vm_task) {
    printf("[rig] FOREIGN_PUSH %s\n", who);
  }
}

/* GAP_EVENT_ADVERTISING_REPORT in the layout ble_advertising_report.rb
 * parses: [0]=0xda [1]=len-2 [2]=event_type [3]=addr_type [4..9]=addr
 * [10]=rssi [11]=data_length [12..]=AD structures. AD carries one
 * complete-local-name entry: "RIG-<seq>". */
static uint16_t
rig_build_adv(uint8_t *p, int seq, uint32_t tin_ms)
{
  char name[24];
  int name_len = snprintf(name, sizeof(name), "RIG-%03d-%08lu", seq,
                           (unsigned long)tin_ms);
  p[0] = 0xda;
  p[2] = 0x00;
  p[3] = 0x00;
  memset(p + 4, 0xA5, 6);
  p[9] = (uint8_t)seq;
  p[10] = 0xC0;
  p[11] = (uint8_t)(2 + name_len);
  p[12] = (uint8_t)(1 + name_len);
  p[13] = 0x09; /* complete local name */
  memcpy(p + 14, name, name_len);
  uint16_t total = (uint16_t)(14 + name_len);
  p[1] = (uint8_t)(total - 2);
  return total;
}

static int
rig_inject(int seq)
{
  static uint8_t adv[32];
  uint32_t tin_ms = (uint32_t)(esp_timer_get_time() / 1000);
  uint16_t len = rig_build_adv(adv, seq, tin_ms);
  return rig_enqueue(adv, len);
}

/* Called from the patched BLE_hci_power_control, on the VM thread, before the
 * port does anything for the call. */
void
rig_power_control_entry(uint8_t power_mode)
{
  if (power_mode == 1) rig_power_on = true;
}

static void
rig_task(void *arg)
{
  (void)arg;
  while (!rig_power_on) {
    vTaskDelay(pdMS_TO_TICKS(100));
  }
  /* Let Ruby consume BTSTACK_EVENT_STATE(working) — synthesized by
   * BLE_hci_power_control — and enter :TC_W4_SCAN_RESULT; adv reports
   * that arrive earlier are dropped by packet_callback by design. */
  vTaskDelay(pdMS_TO_TICKS(2000));
  static const uint8_t state_working[] = { 0x60, 0x01, 0x02 };
  rig_enqueue(state_working, sizeof(state_working));

  printf("[rig] write enq A\n");
  rig_enqueue_write(0x42, (const uint8_t *)"A", 1);
  vTaskDelay(pdMS_TO_TICKS(500));
  printf("[rig] write enq B\n");
  rig_enqueue_write(0x42, (const uint8_t *)"B", 1);
  vTaskDelay(pdMS_TO_TICKS(500));

  for (int seq = 1; seq <= 20; seq++) {
    rig_inject(seq);
    vTaskDelay(pdMS_TO_TICKS(500));
  }
  for (int seq = 21; seq <= 60; seq++) {
    rig_inject(seq);
    vTaskDelay(pdMS_TO_TICKS(10));
  }
  printf("[rig] inject done n=60\n");

  for (int i = 0; i < 20; i++) {
    char tin[12];
    int n = snprintf(tin, sizeof(tin), "%lu", (unsigned long)(esp_timer_get_time() / 1000));
    rig_enqueue_write(0x44, (const uint8_t *)tin, (uint16_t)n);
    vTaskDelay(pdMS_TO_TICKS(100));
  }
  printf("[rig] wlat done n=20\n");

#ifdef PICORUBY_QEMU_EVQ_FLOOD
  static uint8_t flood_payload[FLOOD_PAYLOAD_LEN];
  memset(flood_payload, 0x5a, sizeof(flood_payload));
  int rejected = 0;
  int probes = 0;
  uint32_t begin_ms = (uint32_t)(esp_timer_get_time() / 1000);
  for (int i = 0; i < FLOOD_COUNT; i++) {
    if (rig_enqueue_write(FLOOD_HANDLE, flood_payload, sizeof(flood_payload)) != 0) rejected++;
    if (i % FLOOD_PROBE_EVERY == FLOOD_PROBE_EVERY / 2) {
      /* a write to a second handle while the first is saturated: it must not wait for the flood */
      char tin[12];
      int n = snprintf(tin, sizeof(tin), "%lu", (unsigned long)(esp_timer_get_time() / 1000));
      if (rig_enqueue_write(WLAT_HANDLE, (const uint8_t *)tin, (uint16_t)n) == 0) probes++;
    }
    vTaskDelay(pdMS_TO_TICKS(FLOOD_SPACING_MS));
  }
  uint32_t end_ms = (uint32_t)(esp_timer_get_time() / 1000);
  vTaskDelay(pdMS_TO_TICKS(1000)); /* let Ruby finish its own lines before ours */
  printf("[rig] flood done n=%d rejected=%d begin=%lu end=%lu probes=%d\n", FLOOD_COUNT, rejected,
         (unsigned long)begin_ms, (unsigned long)end_ms, probes);
#endif

  vTaskDelete(NULL);
}

/* Called from the patched picoruby_nimble_start, on the VM thread. */
void
rig_start(void)
{
  static bool started = false;
  rig_record_vm_task();
  rig_stub_install_npl();
  if (picoruby_ble_peripheral_rearm_init != NULL) picoruby_ble_peripheral_rearm_init();
  if (picoruby_nimble_set_write_handles != NULL) {
    /* the injector queues writes to these handles; they get rows the way the port builds its own */
    static const uint16_t rig_handles[] = { 0x42, 0x43, 0x44 };
    picoruby_nimble_set_write_handles(rig_handles, sizeof(rig_handles) / sizeof(rig_handles[0]));
  }
  if (started) return;
  started = true;
  xTaskCreate(rig_task, "evq_rig", RIG_TASK_STACK, NULL, 5, NULL);
}
