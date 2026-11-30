#pragma once
#include <stdint.h>
#include <stdbool.h>
typedef struct MSCSensor MSCSensor;
MSCSensor *msc_open(void);
void msc_close(MSCSensor *sensor);
bool msc_read(MSCSensor *sensor, const char *key, double *value);
bool msc_key_at(MSCSensor *sensor, uint32_t index, char key[5]);
typedef struct MSPower MSPower;
typedef struct { double cpu, gpu, ane, dram; } MSPowerSample;
MSPower *msp_open(int os_major);
MSPowerSample msp_sample(MSPower *power);
void msp_close(MSPower *power);

double ms_energy_watts(int64_t energy, const char *unit, double elapsed);

// This is the app's only bridging header, so the terminal view's one C
// declaration lives here too. Swift imports ncurses without its wide-character
// API, and the narrow addstr counts each byte of a UTF-8 glyph such as █ as a
// column, which corrupts later redraws. The system library exports addwstr;
// the asm label gives it a name that cannot clash with a future import.
#include <wchar.h>
int ms_addwstr(const wchar_t *text) __asm("_addwstr");
