/*
 * cubic_power - HoloCubic deep-sleep helper for the one-key power-off app.
 *
 * The deep-sleep register sequence is ported from ESP-IDF v5.3.2
 * (components/esp_hw_support/port/esp32s3/rtc_sleep.c, Apache-2.0).
 * It is intentionally self-contained so the module has no unresolved firmware
 * symbols; the only ROM call is the internal I2C bias write used by sleep init.
 */

#include <stdint.h>
#include <stddef.h>
#include "module_abi.h"
#include "soc/soc.h"
#include "soc/rtc_cntl_reg.h"
#include "soc/syscon_reg.h"
#include "soc/regi2c_dig_reg.h"

#define EXPORT __attribute__((visibility("default")))
#define IRAM_FN __attribute__((noinline))

#define CUBIC_POWER_RTC_CNTL_DBIAS_1V10 5
#define CUBIC_POWER_RTC_CNTL_DBIAS_SLP 7
#define CUBIC_POWER_DBG_ATTEN_DEEPSLEEP_DEFAULT 12
#define CUBIC_POWER_DBG_ATTEN_DEEPSLEEP_ULTRA_LOW 0
#define CUBIC_POWER_DBG_ATTEN_DEEPSLEEP_NODROP 15
#define CUBIC_POWER_DBG_ATTEN_LIGHTSLEEP_DEFAULT 1
#define CUBIC_POWER_DBG_ATTEN_LIGHTSLEEP_NODROP 15
#define CUBIC_POWER_DBG_ATTEN_MONITOR_DEFAULT 15
#define CUBIC_POWER_BIASSLP_MONITOR_ON 0
#define CUBIC_POWER_PD_CUR_MONITOR_ON 0
#define CUBIC_POWER_BIASSLP_SLEEP_ON 0
#define CUBIC_POWER_PD_CUR_SLEEP_ON 0
#define CUBIC_POWER_BIASSLP_MONITOR_DEFAULT 1
#define CUBIC_POWER_PD_CUR_MONITOR_DEFAULT 1
#define CUBIC_POWER_BIASSLP_SLEEP_DEFAULT 1
#define CUBIC_POWER_PD_CUR_SLEEP_DEFAULT 1
#define CUBIC_POWER_DG_VDD_DRV_B_SLP_DEFAULT 0
#define CUBIC_POWER_ULPCP_TOUCH_START_WAIT_IN_SLEEP 10

#define RTC_SLEEP_PD_DIG                BIT(0)
#define RTC_SLEEP_PD_RTC_PERIPH         BIT(1)
#define RTC_SLEEP_PD_RTC_SLOW_MEM       BIT(2)
#define RTC_SLEEP_PD_RTC_FAST_MEM       BIT(3)
#define RTC_SLEEP_PD_RTC_MEM_FOLLOW_CPU BIT(4)
#define RTC_SLEEP_PD_VDDSDIO            BIT(5)
#define RTC_SLEEP_PD_MODEM              BIT(6)
#define RTC_SLEEP_PD_CPU                BIT(8)
#define RTC_SLEEP_PD_DIG_PERIPH         BIT(9)
#define RTC_SLEEP_PD_INT_8M             BIT(10)
#define RTC_SLEEP_PD_XTAL               BIT(11)
#define RTC_SLEEP_DIG_USE_8M            BIT(16)
#define RTC_SLEEP_USE_ADC_TESEN_MONITOR BIT(17)
#define RTC_SLEEP_NO_ULTRA_LOW          BIT(18)

#define CUBIC_POWER_FORCE_PD_FLAGS (RTC_SLEEP_PD_DIG | RTC_SLEEP_PD_VDDSDIO | RTC_SLEEP_PD_INT_8M | RTC_SLEEP_PD_XTAL | RTC_SLEEP_PD_MODEM)

typedef struct {
    uint32_t lslp_mem_inf_fpu : 1;
    uint32_t rtc_mem_inf_follow_cpu : 1;
    uint32_t rtc_fastmem_pd_en : 1;
    uint32_t rtc_slowmem_pd_en : 1;
    uint32_t rtc_peri_pd_en : 1;
    uint32_t modem_pd_en : 1;
    uint32_t cpu_pd_en : 1;
    uint32_t int_8m_pd_en : 1;
    uint32_t dig_peri_pd_en : 1;
    uint32_t deep_slp : 1;
    uint32_t wdt_flashboot_mod_en : 1;
    uint32_t dig_dbias_slp : 5;
    uint32_t rtc_dbias_slp : 5;
    uint32_t bias_sleep_monitor : 1;
    uint32_t dbg_atten_slp : 4;
    uint32_t bias_sleep_slp : 1;
    uint32_t pd_cur_monitor : 1;
    uint32_t pd_cur_slp : 1;
    uint32_t vddsdio_pd_en : 1;
    uint32_t xtal_fpu : 1;
    uint32_t rtc_regulator_fpu : 1;
    uint32_t deep_slp_reject : 1;
    uint32_t light_slp_reject : 1;
} cubic_sleep_config_t;

typedef void (*rom_i2c_write_reg_mask_fn)(uint8_t block, uint8_t host_id, uint8_t reg_add,
                                          uint8_t msb, uint8_t lsb, uint8_t data);
#define CUBIC_ROM_I2C_WRITE_REG_MASK 0x40005d6cu
/* Volatile pointer: always far-call the ROM through a literal + callx8. */
static rom_i2c_write_reg_mask_fn volatile g_rom_i2c_write_mask =
    (rom_i2c_write_reg_mask_fn)CUBIC_ROM_I2C_WRITE_REG_MASK;
#define REGI2C_WRITE_MASK(block, reg_add, indata) \
    g_rom_i2c_write_mask((uint8_t)(block), (uint8_t)(block##_HOSTID), (uint8_t)(reg_add), \
                         (uint8_t)(reg_add##_MSB), (uint8_t)(reg_add##_LSB), (uint8_t)(indata))

static const char *const TAG = "cubic_power";

/* The module is linked -nostdlib; supply the tiny builtin libc can emit. */
__attribute__((visibility("hidden"))) void *memcpy(void *dst, const void *src, size_t n)
{
    unsigned char *d = (unsigned char *)dst;
    const unsigned char *s = (const unsigned char *)src;
    while (n--) *d++ = *s++;
    return dst;
}

static void sleep_default_config(uint32_t sleep_flags, cubic_sleep_config_t *out_config)
{
    *out_config = (cubic_sleep_config_t){
        .lslp_mem_inf_fpu = 0,
        .rtc_mem_inf_follow_cpu = (sleep_flags & RTC_SLEEP_PD_RTC_MEM_FOLLOW_CPU) ? 1 : 0,
        .rtc_fastmem_pd_en = (sleep_flags & RTC_SLEEP_PD_RTC_FAST_MEM) ? 1 : 0,
        .rtc_slowmem_pd_en = (sleep_flags & RTC_SLEEP_PD_RTC_SLOW_MEM) ? 1 : 0,
        .rtc_peri_pd_en = (sleep_flags & RTC_SLEEP_PD_RTC_PERIPH) ? 1 : 0,
        .modem_pd_en = (sleep_flags & RTC_SLEEP_PD_MODEM) ? 1 : 0,
        .cpu_pd_en = (sleep_flags & RTC_SLEEP_PD_CPU) ? 1 : 0,
        .int_8m_pd_en = (sleep_flags & RTC_SLEEP_PD_INT_8M) ? 1 : 0,
        .dig_peri_pd_en = (sleep_flags & RTC_SLEEP_PD_DIG_PERIPH) ? 1 : 0,
        .deep_slp = (sleep_flags & RTC_SLEEP_PD_DIG) ? 1 : 0,
        .wdt_flashboot_mod_en = 0,
        .vddsdio_pd_en = (sleep_flags & RTC_SLEEP_PD_VDDSDIO) ? 1 : 0,
        .xtal_fpu = (sleep_flags & RTC_SLEEP_PD_XTAL) ? 0 : 1,
        .deep_slp_reject = 1,
        .light_slp_reject = 1,
        .rtc_dbias_slp = CUBIC_POWER_RTC_CNTL_DBIAS_1V10,
    };

    if (sleep_flags & RTC_SLEEP_PD_DIG) {
        out_config->dig_dbias_slp = 0;
        if ((sleep_flags & RTC_SLEEP_USE_ADC_TESEN_MONITOR) || !(sleep_flags & RTC_SLEEP_PD_INT_8M)) {
            out_config->rtc_regulator_fpu = 1;
            out_config->dbg_atten_slp = CUBIC_POWER_DBG_ATTEN_DEEPSLEEP_NODROP;
        } else if (sleep_flags & RTC_SLEEP_NO_ULTRA_LOW) {
            out_config->rtc_regulator_fpu = 1;
            out_config->dbg_atten_slp = CUBIC_POWER_DBG_ATTEN_DEEPSLEEP_DEFAULT;
        } else {
            out_config->rtc_regulator_fpu = 0;
            out_config->dbg_atten_slp = CUBIC_POWER_DBG_ATTEN_DEEPSLEEP_ULTRA_LOW;
        }
    } else {
        out_config->rtc_regulator_fpu = 1;
        if ((sleep_flags & RTC_SLEEP_DIG_USE_8M) || !(sleep_flags & RTC_SLEEP_PD_XTAL)) {
            out_config->dbg_atten_slp = CUBIC_POWER_DBG_ATTEN_LIGHTSLEEP_NODROP;
            out_config->dig_dbias_slp = CUBIC_POWER_RTC_CNTL_DBIAS_1V10;
        } else if (!(sleep_flags & RTC_SLEEP_PD_INT_8M)) {
            out_config->dbg_atten_slp = CUBIC_POWER_DBG_ATTEN_LIGHTSLEEP_NODROP;
            out_config->dig_dbias_slp = 0;
        } else {
            out_config->dbg_atten_slp = CUBIC_POWER_DBG_ATTEN_LIGHTSLEEP_DEFAULT;
            out_config->dig_dbias_slp = CUBIC_POWER_RTC_CNTL_DBIAS_SLP;
        }
    }

    if (!(sleep_flags & RTC_SLEEP_PD_XTAL)) {
        out_config->bias_sleep_monitor = CUBIC_POWER_BIASSLP_MONITOR_ON;
        out_config->pd_cur_monitor = CUBIC_POWER_PD_CUR_MONITOR_ON;
        out_config->bias_sleep_slp = CUBIC_POWER_BIASSLP_SLEEP_ON;
        out_config->pd_cur_slp = CUBIC_POWER_PD_CUR_SLEEP_ON;
    } else {
        out_config->bias_sleep_monitor = CUBIC_POWER_BIASSLP_MONITOR_DEFAULT;
        out_config->pd_cur_monitor = (sleep_flags & RTC_SLEEP_USE_ADC_TESEN_MONITOR)
            ? CUBIC_POWER_PD_CUR_MONITOR_ON : CUBIC_POWER_PD_CUR_MONITOR_DEFAULT;
        out_config->bias_sleep_slp = CUBIC_POWER_BIASSLP_SLEEP_DEFAULT;
        out_config->pd_cur_slp = CUBIC_POWER_PD_CUR_SLEEP_DEFAULT;
    }
}

static void sleep_init(cubic_sleep_config_t cfg)
{
    if (cfg.modem_pd_en) {
        REG_CLR_BIT(RTC_CNTL_DIG_ISO_REG, RTC_CNTL_WIFI_FORCE_NOISO);
        REG_CLR_BIT(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_WIFI_FORCE_PU);
        SET_PERI_REG_MASK(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_WIFI_PD_EN);
    } else {
        CLEAR_PERI_REG_MASK(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_WIFI_PD_EN);
    }

    if (cfg.cpu_pd_en) {
        REG_CLR_BIT(RTC_CNTL_DIG_ISO_REG, RTC_CNTL_CPU_TOP_FORCE_NOISO | RTC_CNTL_CPU_TOP_FORCE_ISO);
        REG_CLR_BIT(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_CPU_TOP_FORCE_PU);
        SET_PERI_REG_MASK(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_CPU_TOP_PD_EN);
    } else {
        CLEAR_PERI_REG_MASK(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_CPU_TOP_PD_EN);
    }

    if (cfg.dig_peri_pd_en) {
        REG_CLR_BIT(RTC_CNTL_DIG_ISO_REG, RTC_CNTL_DG_PERI_FORCE_NOISO | RTC_CNTL_DG_PERI_FORCE_ISO);
        REG_CLR_BIT(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_DG_PERI_FORCE_PU);
        SET_PERI_REG_MASK(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_DG_PERI_PD_EN);
    } else {
        CLEAR_PERI_REG_MASK(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_DG_PERI_PD_EN);
    }

    if (cfg.rtc_peri_pd_en) {
        REG_CLR_BIT(RTC_CNTL_PWC_REG, RTC_CNTL_FORCE_NOISO | RTC_CNTL_FORCE_ISO | RTC_CNTL_FORCE_PU);
        SET_PERI_REG_MASK(RTC_CNTL_PWC_REG, RTC_CNTL_PD_EN);
    } else {
        CLEAR_PERI_REG_MASK(RTC_CNTL_PWC_REG, RTC_CNTL_PD_EN);
    }

    REGI2C_WRITE_MASK(I2C_DIG_REG, I2C_DIG_REG_EXT_RTC_DREG_SLEEP, cfg.rtc_dbias_slp);
    REGI2C_WRITE_MASK(I2C_DIG_REG, I2C_DIG_REG_EXT_DIG_DREG_SLEEP, cfg.dig_dbias_slp);

    REG_SET_FIELD(RTC_CNTL_BIAS_CONF_REG, RTC_CNTL_DBG_ATTEN_DEEP_SLP, cfg.dbg_atten_slp);
    REG_SET_FIELD(RTC_CNTL_BIAS_CONF_REG, RTC_CNTL_BIAS_SLEEP_DEEP_SLP, cfg.bias_sleep_slp);
    REG_SET_FIELD(RTC_CNTL_BIAS_CONF_REG, RTC_CNTL_PD_CUR_DEEP_SLP, cfg.pd_cur_slp);

    REG_SET_FIELD(RTC_CNTL_BIAS_CONF_REG, RTC_CNTL_DBG_ATTEN_MONITOR, CUBIC_POWER_DBG_ATTEN_MONITOR_DEFAULT);
    REG_SET_FIELD(RTC_CNTL_BIAS_CONF_REG, RTC_CNTL_BIAS_SLEEP_MONITOR, cfg.bias_sleep_monitor);
    REG_SET_FIELD(RTC_CNTL_BIAS_CONF_REG, RTC_CNTL_PD_CUR_MONITOR, cfg.pd_cur_monitor);

    if (cfg.deep_slp) {
        SET_PERI_REG_MASK(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_DG_WRAP_PD_EN);
        CLEAR_PERI_REG_MASK(RTC_CNTL_ANA_CONF_REG,
                            RTC_CNTL_CKGEN_I2C_PU | RTC_CNTL_PLL_I2C_PU |
                            RTC_CNTL_RFRX_PBUS_PU | RTC_CNTL_TXRF_I2C_PU);
        CLEAR_PERI_REG_MASK(RTC_CNTL_OPTIONS0_REG, RTC_CNTL_BB_I2C_FORCE_PU);
    } else {
        REG_SET_FIELD(RTC_CNTL_REGULATOR_DRV_CTRL_REG, RTC_CNTL_DG_VDD_DRV_B_SLP, CUBIC_POWER_DG_VDD_DRV_B_SLP_DEFAULT);
        CLEAR_PERI_REG_MASK(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_DG_WRAP_PD_EN);
    }

    SET_PERI_REG_MASK(RTC_CNTL_DIG_PWC_REG, RTC_CNTL_LSLP_MEM_FORCE_PU);
    SET_PERI_REG_MASK(RTC_CNTL_PWC_REG, RTC_CNTL_FASTMEM_FORCE_LPU);
    SET_PERI_REG_MASK(RTC_CNTL_PWC_REG, RTC_CNTL_SLOWMEM_FORCE_LPU);

    REG_SET_FIELD(RTC_CNTL_REG, RTC_CNTL_REGULATOR_FORCE_PU, cfg.rtc_regulator_fpu);
    if (!cfg.int_8m_pd_en) {
        REG_SET_BIT(RTC_CNTL_CLK_CONF_REG, RTC_CNTL_CK8M_FORCE_PU);
    } else {
        REG_CLR_BIT(RTC_CNTL_CLK_CONF_REG, RTC_CNTL_CK8M_FORCE_PU);
    }

    REG_CLR_BIT(RTC_CNTL_SDIO_CONF_REG, RTC_CNTL_SDIO_FORCE);
    REG_SET_FIELD(RTC_CNTL_SDIO_CONF_REG, RTC_CNTL_SDIO_PD_EN, cfg.vddsdio_pd_en);

    REG_SET_FIELD(RTC_CNTL_SLP_REJECT_CONF_REG, RTC_CNTL_DEEP_SLP_REJECT_EN, cfg.deep_slp_reject);
    REG_SET_FIELD(RTC_CNTL_SLP_REJECT_CONF_REG, RTC_CNTL_LIGHT_SLP_REJECT_EN, cfg.light_slp_reject);
    REG_SET_FIELD(RTC_CNTL_TIMER2_REG, RTC_CNTL_ULPCP_TOUCH_START_WAIT, CUBIC_POWER_ULPCP_TOUCH_START_WAIT_IN_SLEEP);

    REG_SET_FIELD(RTC_CNTL_OPTIONS0_REG, RTC_CNTL_XTL_FORCE_PU, cfg.xtal_fpu);
    REG_SET_FIELD(RTC_CNTL_CLK_CONF_REG, RTC_CNTL_XTAL_GLOBAL_FORCE_NOGATING, cfg.xtal_fpu);
}

/* Never returns once the sleep state machine accepts RTC_CNTL_SLEEP_EN. */
static IRAM_FN void sleep_start(uint32_t wakeup_opt, uint32_t reject_opt)
{
    REG_SET_FIELD(RTC_CNTL_WAKEUP_STATE_REG, RTC_CNTL_WAKEUP_ENA, wakeup_opt);
    REG_SET_FIELD(RTC_CNTL_SLP_REJECT_CONF_REG, RTC_CNTL_SLEEP_REJECT_ENA, reject_opt);

    SET_PERI_REG_MASK(RTC_CNTL_INT_CLR_REG,
                      RTC_CNTL_SLP_REJECT_INT_CLR | RTC_CNTL_SLP_WAKEUP_INT_CLR);

    /* Trigger the RTC power state machine: digital domain and rails go down. */
    SET_PERI_REG_MASK(RTC_CNTL_STATE0_REG, RTC_CNTL_SLEEP_EN);

    for (;;) {
        uint32_t raw = REG_READ(RTC_CNTL_INT_RAW_REG);
        if (raw & (RTC_CNTL_SLP_REJECT_INT_RAW | RTC_CNTL_SLP_WAKEUP_INT_RAW)) {
            SET_PERI_REG_MASK(RTC_CNTL_INT_CLR_REG,
                              RTC_CNTL_SLP_REJECT_INT_CLR | RTC_CNTL_SLP_WAKEUP_INT_CLR);
            return;
        }
    }
}

static IRAM_FN void cubic_power_enter_deep_sleep(void)
{
    cubic_sleep_config_t config;
    sleep_default_config(CUBIC_POWER_FORCE_PD_FLAGS, &config);
    sleep_init(config);
    /* No wake source: only re-applying USB power reboots the device. */
    sleep_start(0, 0);
    /* Should not be reached; keep the core halted if sleep was rejected. */
    for (;;) {
        __asm__ __volatile__("waiti 0");
    }
}

typedef struct {
    module_host_api_v2 host;
    uint32_t owner;
} cubic_power_instance_t;

static cubic_power_instance_t *g_instance;

static const module_manifest_t g_manifest = {
    MODULE_MANIFEST_MAGIC,
    MODULE_SDK_VERSION,
    sizeof(module_manifest_t),
    "cubic_power",
    "1.0.0",
    "ESP32-S3 deep-sleep helper for HoloCubic",
    0,
    MODULE_BOOTSTRAP_ABI_VERSION,
};

static int l_ping(lua_State *L)
{
    cubic_power_instance_t *inst = (cubic_power_instance_t *)g_instance;
    if (!inst) {
        inst = (cubic_power_instance_t *)g_instance;
    }
    (void)inst;
    lua_State *state = L;
    module_host_api_v2 *h = &g_instance->host;
    h->lua.newtable(state);
    h->lua.pushboolean(state, 1);
    h->lua.setfield(state, -2, "ok");
    h->lua.pushstring(state, "cubic_power");
    h->lua.setfield(state, -2, "module");
    h->lua.pushstring(state, "1.0.0");
    h->lua.setfield(state, -2, "version");
    h->lua.pushinteger(state, (int64_t)CUBIC_ROM_I2C_WRITE_REG_MASK);
    h->lua.setfield(state, -2, "rom_i2c_mask");
    h->lua.pushinteger(state, (int64_t)CUBIC_POWER_FORCE_PD_FLAGS);
    h->lua.setfield(state, -2, "sleep_flags");
    return 1;
}

static int l_diagnose(lua_State *L)
{
    module_host_api_v2 *h = &g_instance->host;
    cubic_sleep_config_t cfg;
    sleep_default_config(CUBIC_POWER_FORCE_PD_FLAGS, &cfg);
    h->lua.newtable(L);
    h->lua.pushinteger(L, (int64_t)CUBIC_POWER_FORCE_PD_FLAGS);
    h->lua.setfield(L, -2, "flags");
    h->lua.pushinteger(L, (int64_t)cfg.deep_slp);
    h->lua.setfield(L, -2, "deep_slp");
    h->lua.pushinteger(L, (int64_t)cfg.dig_dbias_slp);
    h->lua.setfield(L, -2, "dig_dbias_slp");
    h->lua.pushinteger(L, (int64_t)cfg.rtc_dbias_slp);
    h->lua.setfield(L, -2, "rtc_dbias_slp");
    h->lua.pushinteger(L, (int64_t)cfg.rtc_regulator_fpu);
    h->lua.setfield(L, -2, "rtc_regulator_fpu");
    h->lua.pushinteger(L, (int64_t)cfg.vddsdio_pd_en);
    h->lua.setfield(L, -2, "vddsdio_pd_en");
    h->lua.pushinteger(L, (int64_t)cfg.modem_pd_en);
    h->lua.setfield(L, -2, "modem_pd_en");
    h->lua.pushinteger(L, (int64_t)cfg.int_8m_pd_en);
    h->lua.setfield(L, -2, "int_8m_pd_en");
    h->lua.pushinteger(L, (int64_t)cfg.xtal_fpu);
    h->lua.setfield(L, -2, "xtal_fpu");
    h->lua.pushinteger(L, (int64_t)cfg.rtc_peri_pd_en);
    h->lua.setfield(L, -2, "rtc_peri_pd_en");
    h->lua.pushinteger(L, (int64_t)cfg.cpu_pd_en);
    h->lua.setfield(L, -2, "cpu_pd_en");
    h->lua.pushinteger(L, (int64_t)cfg.bias_sleep_slp);
    h->lua.setfield(L, -2, "bias_sleep_slp");
    h->lua.pushinteger(L, (int64_t)cfg.pd_cur_slp);
    h->lua.setfield(L, -2, "pd_cur_slp");
    h->lua.pushinteger(L, (int64_t)cfg.dbg_atten_slp);
    h->lua.setfield(L, -2, "dbg_atten_slp");
    h->lua.pushstring(L, TAG);
    h->lua.setfield(L, -2, "tag");
    return 1;
}

static int l_off(lua_State *L)
{
    (void)L;
    cubic_power_enter_deep_sleep();
    lua_State *state = L;
    module_host_api_v2 *h = &g_instance->host;
    h->lua.pushboolean(state, 0);
    return 1;
}

EXPORT const module_manifest_t *module_query_v1(void)
{
    return &g_manifest;
}

EXPORT int32_t module_create_v2(module_host_resolve_v2_fn resolve,
                                void *resolve_ctx,
                                const module_open_info_t *info,
                                void **out_instance)
{
    module_host_api_v2 host;
    int32_t err;

    if (!resolve || !out_instance) return MODULE_ERR_INVALID_ARG;
    *out_instance = NULL;

    err = module_sdk_resolve_host_v2(resolve, resolve_ctx, &host);
    if (err != MODULE_OK) return err;

    cubic_power_instance_t *inst = (cubic_power_instance_t *)host.heap.calloc(
        1, sizeof(*inst), MODULE_HEAP_INTERNAL | MODULE_HEAP_8BIT);
    if (!inst) return MODULE_ERR_NO_MEMORY;

    inst->host = host;
    if (info && info->size >= offsetof(module_open_info_t, owner_token) + sizeof(info->owner_token)) {
        inst->owner = info->owner_token;
    }
    g_instance = inst;
    *out_instance = inst;
    return MODULE_OK;
}

EXPORT int32_t module_luaopen_v1(void *instance, lua_State *L)
{
    cubic_power_instance_t *inst = (cubic_power_instance_t *)instance;
    g_instance = inst;
    module_host_api_v2 *h = &inst->host;

    h->lua.newtable(L);
    h->lua.pushcclosure(L, l_ping, 0);
    h->lua.setfield(L, -2, "ping");
    h->lua.pushcclosure(L, l_diagnose, 0);
    h->lua.setfield(L, -2, "diagnose");
    h->lua.pushcclosure(L, l_off, 0);
    h->lua.setfield(L, -2, "off");
    return MODULE_OK;
}

EXPORT void module_destroy_v1(void *instance)
{
    cubic_power_instance_t *inst = (cubic_power_instance_t *)instance;
    if (!inst) return;
    if (g_instance == inst) g_instance = NULL;
    inst->host.heap.free(inst);
}
