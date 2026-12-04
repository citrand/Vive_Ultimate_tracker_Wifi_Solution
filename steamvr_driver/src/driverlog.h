//============ Copyright (c) Valve Corporation, All rights reserved. ============
#pragma once

#include <string>
#include <openvr_driver.h>

extern void DriverLog( const char *pchFormat, ... );

// Logs only when the "debug_log" driver setting is true (or in _DEBUG builds).
extern void DebugDriverLog( const char *pchFormat, ... );

extern void SetDriverDebugLogEnabled( bool enabled );
extern bool IsDriverDebugLogEnabled();