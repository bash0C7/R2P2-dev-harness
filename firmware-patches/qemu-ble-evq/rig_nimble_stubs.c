/*
 * NimBLE call stubs of the qemu-ble-evq rig.
 *
 * The NimBLE host does not run under QEMU: there is no controller, and a
 * ble_gap_* call dereferences state the host never built. r2p2-esp32.patch
 * renames the calls the port makes (-Dble_gap_adv_stop=rig_ble_gap_adv_stop
 * and so on) for the port sources and this file only, so everything else in
 * the port runs as it is and these functions answer in place of the host. They
 * are defined here under the NimBLE names; the same renaming turns the
 * definitions into the rig_ ones.
 *
 * What the stubs model of the host:
 *   advertising   active after ble_gap_adv_start returned 0, until ble_gap_adv_stop
 *   discovery     active after ble_gap_disc returned 0, until ble_gap_disc_cancel
 *   connect       ble_gap_connect starts an attempt that stays pending and never
 *                 answers; ble_gap_conn_cancel ends it
 *   callouts      ble_npl_callout_* go through npl_funcs, which the host never initialises under
 *                 QEMU; rig_stub_install_npl() gives it a table with the callout functions only,
 *                 built on esp_timer: the callback runs from the esp_timer task, standing in for
 *                 the host task. ble_npl_time_ms_to_ticks32 is the identity, as in the esp_timer
 *                 mode of the porting layer.
 */
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "host/ble_hs.h"
#include "host/ble_gap.h"
#include "host/util/util.h"
#include "nimble/nimble_port.h"
#include "esp_timer.h"

#include "ble_common.h"

static volatile bool adv_active = false;
static volatile bool disc_active = false;
static volatile bool conn_pending = false;

int
ble_gap_adv_stop(void)
{
  bool was = adv_active;
  adv_active = false;
  return was ? 0 : BLE_HS_EALREADY;
}

int
ble_gap_adv_set_data(const uint8_t *data, int data_len)
{
  (void)data;
  (void)data_len;
  return 0;
}

int
ble_gap_adv_start(uint8_t own_addr_type, const ble_addr_t *direct_addr,
                  int32_t duration_ms,
                  const struct ble_gap_adv_params *adv_params,
                  ble_gap_event_fn *cb, void *cb_arg)
{
  (void)own_addr_type;
  (void)direct_addr;
  (void)duration_ms;
  (void)adv_params;
  (void)cb;
  (void)cb_arg;
  adv_active = true;
  return 0;
}

int
ble_gap_adv_active(void)
{
  return adv_active;
}

int
ble_gap_terminate(uint16_t conn_handle, uint8_t hci_reason)
{
  (void)conn_handle;
  (void)hci_reason;
  return 0;
}

int
ble_gap_conn_active(void)
{
  return conn_pending;
}

int
ble_gap_conn_cancel(void)
{
  if (!conn_pending) return BLE_HS_EALREADY;
  conn_pending = false;
  return 0;
}

int
ble_gap_disc(uint8_t own_addr_type, int32_t duration_ms,
             const struct ble_gap_disc_params *disc_params,
             ble_gap_event_fn *cb, void *cb_arg)
{
  (void)own_addr_type;
  (void)duration_ms;
  (void)disc_params;
  (void)cb;
  (void)cb_arg;
  disc_active = true;
  return 0;
}

int
ble_gap_disc_cancel(void)
{
  bool was = disc_active;
  disc_active = false;
  return was ? 0 : BLE_HS_EALREADY;
}

int
ble_gap_disc_active(void)
{
  return disc_active;
}

int
ble_gap_connect(uint8_t own_addr_type, const ble_addr_t *peer_addr,
                int32_t duration_ms,
                const struct ble_gap_conn_params *params,
                ble_gap_event_fn *cb, void *cb_arg)
{
  (void)own_addr_type;
  (void)peer_addr;
  (void)duration_ms;
  (void)params;
  (void)cb;
  (void)cb_arg;
  if (conn_pending) return BLE_HS_EALREADY;
  conn_pending = true;
  return 0;
}

int
ble_gap_conn_find(uint16_t handle, struct ble_gap_conn_desc *out_desc)
{
  (void)handle;
  (void)out_desc;
  return BLE_HS_ENOTCONN;
}

int
ble_hs_id_copy_addr(uint8_t id_addr_type, uint8_t *out_id_addr, int *out_is_nrpa)
{
  (void)id_addr_type;
  if (out_id_addr != NULL) memset(out_id_addr, 0, 6);
  if (out_is_nrpa != NULL) *out_is_nrpa = 0;
  return 0;
}

int
ble_hs_util_ensure_addr(int prefer_random)
{
  (void)prefer_random;
  return 0;
}

int
ble_hs_id_infer_auto(int privacy, uint8_t *out_addr_type)
{
  (void)privacy;
  if (out_addr_type != NULL) *out_addr_type = 0;
  return 0;
}

/* The callout functions the port uses reach the porting layer through npl_funcs, a table the
 * host fills in nimble_port_init(), which the rig never runs. The rig's table has the callout
 * functions and the millisecond conversion only. */
struct rig_callout {
  esp_timer_handle_t timer;
  ble_npl_event_fn *fn;
  void *arg;
  struct ble_npl_event ev;
};

static void
rig_callout_fire(void *arg)
{
  struct rig_callout *rc = arg;
  rc->ev.event = rc->arg;
  rc->fn(&rc->ev);
}

static int
rig_npl_callout_init(struct ble_npl_callout *co, struct ble_npl_eventq *evq,
                     ble_npl_event_fn *ev_cb, void *ev_arg)
{
  (void)evq;
  struct rig_callout *rc = co->co;
  if (rc == NULL) {
    rc = calloc(1, sizeof(*rc));
    const esp_timer_create_args_t args = { .callback = rig_callout_fire, .arg = rc, .name = "evq_callout" };
    if (rc == NULL || esp_timer_create(&args, &rc->timer) != ESP_OK) return -1;
    co->co = rc;
  }
  rc->fn = ev_cb;
  rc->arg = ev_arg;
  return 0;
}

static ble_npl_error_t
rig_npl_callout_reset(struct ble_npl_callout *co, ble_npl_time_t ticks)
{
  struct rig_callout *rc = co->co;
  esp_timer_stop(rc->timer);
  return esp_timer_start_once(rc->timer, (uint64_t)ticks * 1000) == ESP_OK ? BLE_NPL_OK : BLE_NPL_ERROR;
}

static void
rig_npl_callout_stop(struct ble_npl_callout *co)
{
  struct rig_callout *rc = co->co;
  if (rc == NULL) return;
  esp_timer_stop(rc->timer);
}

static void
rig_npl_callout_deinit(struct ble_npl_callout *co)
{
  struct rig_callout *rc = co->co;
  if (rc == NULL) return;
  esp_timer_stop(rc->timer);
  esp_timer_delete(rc->timer);
  free(rc);
  co->co = NULL;
}

static ble_npl_time_t
rig_npl_ms_to_ticks32(uint32_t ms)
{
  return ms;
}

static struct npl_funcs_t rig_npl = {
  .p_ble_npl_callout_init = rig_npl_callout_init,
  .p_ble_npl_callout_reset = rig_npl_callout_reset,
  .p_ble_npl_callout_stop = rig_npl_callout_stop,
  .p_ble_npl_callout_deinit = rig_npl_callout_deinit,
  .p_ble_npl_time_ms_to_ticks32 = rig_npl_ms_to_ticks32,
};

void
rig_stub_install_npl(void)
{
  if (npl_funcs == NULL) npl_funcs = &rig_npl;
}

struct ble_npl_eventq *
nimble_port_get_dflt_eventq(void)
{
  static struct ble_npl_eventq rig_eventq;
  return &rig_eventq;
}
