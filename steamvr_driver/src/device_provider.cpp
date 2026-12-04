#include "device_provider.h"

#include "driverlog.h"

#include <cstdio>
#include <utility>

#ifndef UTK_DRIVER_BUILD_ID
#define UTK_DRIVER_BUILD_ID "dev"
#endif

namespace
{
// Devices are added only for trackers that connect, so this is just a safety cap.
constexpr size_t kMaxTrackers = 16;
const char *kSettingsSection = "driver_utk_wifi_tracker";
const char *kUdpBindHostKey = "udp_bind_host";
const char *kUdpPortKey = "udp_port";
const char *kStaleTimeoutSecondsKey = "stale_timeout_seconds";
const char *kDebugLogKey = "debug_log";
const char *kDisconnectTimeoutSecondsKey = "disconnect_timeout_seconds";
const char *kControlApiPortKey = "control_api_port";
const char *kPredictionEnabledKey = "prediction_enabled";
const char *kSmoothingEnabledKey = "smoothing_enabled";
const char *kStatusHysteresisEnabledKey = "status_hysteresis_enabled";
const char *kHoldUsesLastRawValidPoseKey = "hold_uses_last_raw_valid_pose";
const char *kRequireStatus2ForRecoveryKey = "require_status2_for_recovery";
const char *kPositionPredictionMaxSecondsKey = "position_prediction_max_seconds";
const char *kRotationPredictionMaxSecondsKey = "rotation_prediction_max_seconds";
const char *kPredictionDeadbandSecondsKey = "prediction_deadband_seconds";
const char *kMaxPredictionVelocityMpsKey = "max_prediction_velocity_mps";
const char *kMaxPredictionAngularVelocityRadpsKey = "max_prediction_angular_velocity_radps";
const char *kPositionFilterMinAlphaKey = "position_filter_min_alpha";
const char *kPositionFilterMaxAlphaKey = "position_filter_max_alpha";
const char *kPositionFilterVelocityScaleKey = "position_filter_velocity_scale";
const char *kRotationFilterMinAlphaKey = "rotation_filter_min_alpha";
const char *kRotationFilterMaxAlphaKey = "rotation_filter_max_alpha";
const char *kRotationFilterAngularScaleKey = "rotation_filter_angular_scale";
const char *kHoldTimeoutSecondsKey = "hold_timeout_seconds";
const char *kValidEnterFramesKey = "valid_enter_frames";
const char *kRecoveryEnterFramesKey = "recovery_enter_frames";
const char *kInvalidEnterFramesKey = "invalid_enter_frames";
const char *kStatus4RequiresMotionKey = "status4_requires_motion";
const char *kStatus4MotionEpsilonMpsKey = "status4_motion_epsilon_mps";
const char *kStatus4PositionEpsilonMKey = "status4_position_epsilon_m";
const char *kValidPoseMaxAgeSecondsKey = "valid_pose_max_age_seconds";
const char *kEstimatedPoseTimeMaxAgeSecondsKey = "estimated_pose_time_max_age_seconds";
const char *kPoseTimeOffsetMinSecondsKey = "pose_time_offset_min_seconds";
const char *kPoseTimeOffsetMaxSecondsKey = "pose_time_offset_max_seconds";

std::string GetStringSetting( const char *key, const char *fallback )
{
	char value[1024] = {};
	vr::EVRSettingsError error = vr::VRSettingsError_None;
	vr::VRSettings()->GetString( kSettingsSection, key, value, sizeof( value ), &error );
	if ( error != vr::VRSettingsError_None || value[0] == '\0' )
		return fallback;
	return value;
}

int32_t GetIntSetting( const char *key, int32_t fallback )
{
	vr::EVRSettingsError error = vr::VRSettingsError_None;
	const int32_t value = vr::VRSettings()->GetInt32( kSettingsSection, key, &error );
	return error == vr::VRSettingsError_None ? value : fallback;
}

float GetFloatSetting( const char *key, float fallback )
{
	vr::EVRSettingsError error = vr::VRSettingsError_None;
	const float value = vr::VRSettings()->GetFloat( kSettingsSection, key, &error );
	return error == vr::VRSettingsError_None ? value : fallback;
}

bool GetBoolSetting( const char *key, bool fallback )
{
	vr::EVRSettingsError error = vr::VRSettingsError_None;
	const bool value = vr::VRSettings()->GetBool( kSettingsSection, key, &error );
	return error == vr::VRSettingsError_None ? value : fallback;
}

double ClampDouble( double value, double minimum, double maximum )
{
	if ( value < minimum )
		return minimum;
	if ( value > maximum )
		return maximum;
	return value;
}

uint32_t ClampFrameCount( int32_t value, uint32_t fallback )
{
	if ( value < 1 )
		return fallback;
	if ( value > 240 )
		return 240;
	return static_cast<uint32_t>( value );
}

UtkWifiTrackerTuning LoadTrackerTuning()
{
	UtkWifiTrackerTuning tuning;
	tuning.prediction_enabled = GetBoolSetting( kPredictionEnabledKey, tuning.prediction_enabled );
	tuning.smoothing_enabled = GetBoolSetting( kSmoothingEnabledKey, tuning.smoothing_enabled );
	tuning.status_hysteresis_enabled = GetBoolSetting( kStatusHysteresisEnabledKey, tuning.status_hysteresis_enabled );
	tuning.hold_uses_last_raw_valid_pose = GetBoolSetting( kHoldUsesLastRawValidPoseKey, tuning.hold_uses_last_raw_valid_pose );
	tuning.require_status2_for_recovery = GetBoolSetting( kRequireStatus2ForRecoveryKey, tuning.require_status2_for_recovery );
	tuning.position_prediction_max_seconds =
		ClampDouble( GetFloatSetting( kPositionPredictionMaxSecondsKey, static_cast<float>( tuning.position_prediction_max_seconds ) ), 0.0, 0.25 );
	tuning.rotation_prediction_max_seconds =
		ClampDouble( GetFloatSetting( kRotationPredictionMaxSecondsKey, static_cast<float>( tuning.rotation_prediction_max_seconds ) ), 0.0, 0.25 );
	tuning.prediction_deadband_seconds =
		ClampDouble( GetFloatSetting( kPredictionDeadbandSecondsKey, static_cast<float>( tuning.prediction_deadband_seconds ) ), 0.0, 0.05 );
	tuning.max_prediction_velocity_mps =
		ClampDouble( GetFloatSetting( kMaxPredictionVelocityMpsKey, static_cast<float>( tuning.max_prediction_velocity_mps ) ), 0.0, 100.0 );
	tuning.max_prediction_angular_velocity_radps = ClampDouble(
		GetFloatSetting( kMaxPredictionAngularVelocityRadpsKey, static_cast<float>( tuning.max_prediction_angular_velocity_radps ) ), 0.0, 200.0 );
	tuning.position_filter_min_alpha =
		ClampDouble( GetFloatSetting( kPositionFilterMinAlphaKey, static_cast<float>( tuning.position_filter_min_alpha ) ), 0.0, 1.0 );
	tuning.position_filter_max_alpha =
		ClampDouble( GetFloatSetting( kPositionFilterMaxAlphaKey, static_cast<float>( tuning.position_filter_max_alpha ) ), 0.0, 1.0 );
	tuning.position_filter_velocity_scale =
		ClampDouble( GetFloatSetting( kPositionFilterVelocityScaleKey, static_cast<float>( tuning.position_filter_velocity_scale ) ), 0.001, 100.0 );
	tuning.rotation_filter_min_alpha =
		ClampDouble( GetFloatSetting( kRotationFilterMinAlphaKey, static_cast<float>( tuning.rotation_filter_min_alpha ) ), 0.0, 1.0 );
	tuning.rotation_filter_max_alpha =
		ClampDouble( GetFloatSetting( kRotationFilterMaxAlphaKey, static_cast<float>( tuning.rotation_filter_max_alpha ) ), 0.0, 1.0 );
	tuning.rotation_filter_angular_scale =
		ClampDouble( GetFloatSetting( kRotationFilterAngularScaleKey, static_cast<float>( tuning.rotation_filter_angular_scale ) ), 0.001, 200.0 );
	tuning.hold_timeout_seconds =
		ClampDouble( GetFloatSetting( kHoldTimeoutSecondsKey, static_cast<float>( tuning.hold_timeout_seconds ) ), 0.0, 2.0 );
	tuning.valid_enter_frames = ClampFrameCount( GetIntSetting( kValidEnterFramesKey, static_cast<int32_t>( tuning.valid_enter_frames ) ), tuning.valid_enter_frames );
	tuning.recovery_enter_frames =
		ClampFrameCount( GetIntSetting( kRecoveryEnterFramesKey, static_cast<int32_t>( tuning.recovery_enter_frames ) ), tuning.recovery_enter_frames );
	tuning.invalid_enter_frames =
		ClampFrameCount( GetIntSetting( kInvalidEnterFramesKey, static_cast<int32_t>( tuning.invalid_enter_frames ) ), tuning.invalid_enter_frames );
	tuning.status4_requires_motion = GetBoolSetting( kStatus4RequiresMotionKey, tuning.status4_requires_motion );
	tuning.status4_motion_epsilon_mps =
		ClampDouble( GetFloatSetting( kStatus4MotionEpsilonMpsKey, static_cast<float>( tuning.status4_motion_epsilon_mps ) ), 0.0, 2.0 );
	tuning.status4_position_epsilon_m =
		ClampDouble( GetFloatSetting( kStatus4PositionEpsilonMKey, static_cast<float>( tuning.status4_position_epsilon_m ) ), 0.0, 0.1 );
	tuning.valid_pose_max_age_seconds =
		ClampDouble( GetFloatSetting( kValidPoseMaxAgeSecondsKey, static_cast<float>( tuning.valid_pose_max_age_seconds ) ), 0.0, 2.0 );
	tuning.estimated_pose_time_max_age_seconds = ClampDouble(
		GetFloatSetting( kEstimatedPoseTimeMaxAgeSecondsKey, static_cast<float>( tuning.estimated_pose_time_max_age_seconds ) ), 0.0, 1.0 );
	tuning.pose_time_offset_min_seconds =
		ClampDouble( GetFloatSetting( kPoseTimeOffsetMinSecondsKey, static_cast<float>( tuning.pose_time_offset_min_seconds ) ), -1.0, 0.0 );
	tuning.pose_time_offset_max_seconds =
		ClampDouble( GetFloatSetting( kPoseTimeOffsetMaxSecondsKey, static_cast<float>( tuning.pose_time_offset_max_seconds ) ), 0.0, 1.0 );
	tuning.disconnect_timeout_seconds =
		ClampDouble( GetFloatSetting( kDisconnectTimeoutSecondsKey, static_cast<float>( tuning.disconnect_timeout_seconds ) ), 0.5, 600.0 );
	if ( tuning.position_filter_min_alpha > tuning.position_filter_max_alpha )
		std::swap( tuning.position_filter_min_alpha, tuning.position_filter_max_alpha );
	if ( tuning.rotation_filter_min_alpha > tuning.rotation_filter_max_alpha )
		std::swap( tuning.rotation_filter_min_alpha, tuning.rotation_filter_max_alpha );
	return tuning;
}
}

vr::EVRInitError UtkWifiDeviceProvider::Init( vr::IVRDriverContext *driver_context )
{
	VR_INIT_SERVER_DRIVER_CONTEXT( driver_context );

	const std::string bind_host = GetStringSetting( kUdpBindHostKey, "127.0.0.1" );
	const int32_t udp_port = GetIntSetting( kUdpPortKey, 5557 );
	const float stale_timeout_seconds = GetFloatSetting( kStaleTimeoutSecondsKey, 2.0f );
	const UtkWifiTrackerTuning tuning = LoadTrackerTuning();
	SetDriverDebugLogEnabled( GetBoolSetting( kDebugLogKey, false ) );
	DriverLog( "debug_log=%d", IsDriverDebugLogEnabled() ? 1 : 0 );
	DriverLog( "driver %s, UTKS envelope v%u", UTK_DRIVER_BUILD_ID, static_cast<unsigned>( UdpPoseReceiver::kSerialEnvelopeVersion ) );
	stale_timeout_seconds_ = stale_timeout_seconds;
	tuning_ = tuning;

	DriverLog(
		"tuning prediction=%d smoothing=%d hysteresis=%d hold_last_valid=%d require_status2_recovery=%d pred_pos=%.3f pred_rot=%.3f hold=%.3f valid_frames=%u recovery_frames=%u invalid_frames=%u status4_motion=%d status4_eps=[%.3f mps, %.4f m] valid_max_age=%.3f estimated_max_age=%.3f offset=[%.3f, %.3f]",
		tuning.prediction_enabled ? 1 : 0,
		tuning.smoothing_enabled ? 1 : 0,
		tuning.status_hysteresis_enabled ? 1 : 0,
		tuning.hold_uses_last_raw_valid_pose ? 1 : 0,
		tuning.require_status2_for_recovery ? 1 : 0,
		tuning.position_prediction_max_seconds,
		tuning.rotation_prediction_max_seconds,
		tuning.hold_timeout_seconds,
		tuning.valid_enter_frames,
		tuning.recovery_enter_frames,
		tuning.invalid_enter_frames,
		tuning.status4_requires_motion ? 1 : 0,
		tuning.status4_motion_epsilon_mps,
		tuning.status4_position_epsilon_m,
		tuning.valid_pose_max_age_seconds,
		tuning.estimated_pose_time_max_age_seconds,
		tuning.pose_time_offset_min_seconds,
		tuning.pose_time_offset_max_seconds );

	receiver_ = std::make_unique<UdpPoseReceiver>();
	if ( !receiver_->Start( bind_host, static_cast<uint16_t>( udp_port ), kMaxTrackers ) )
	{
		DriverLog( "failed to start UDP receiver on %s:%d", bind_host.c_str(), udp_port );
		return vr::VRInitError_Driver_Failed;
	}
	DriverLog( "up to %u trackers on UDP %s:%d, disconnect_timeout=%.1fs",
		static_cast<unsigned>( kMaxTrackers ), bind_host.c_str(), udp_port, tuning.disconnect_timeout_seconds );
	const int32_t control_api_port = GetIntSetting( kControlApiPortKey, 19005 );
	if ( control_api_port > 0 && control_api_port <= 65535 )
		control_.Start( static_cast<uint16_t>( control_api_port ) );
	return vr::VRInitError_None;
}

void UtkWifiDeviceProvider::Cleanup()
{
	control_.Stop();
	if ( receiver_ )
		receiver_->Stop();
	trackers_.clear();
	receiver_.reset();
}

const char *const *UtkWifiDeviceProvider::GetInterfaceVersions()
{
	return vr::k_InterfaceVersions;
}

void UtkWifiDeviceProvider::RunFrame()
{
	vr::VREvent_t event{};
	while ( vr::VRServerDriverHost()->PollNextEvent( &event, sizeof( event ) ) )
	{
		if ( event.eventType == vr::VREvent_EnterStandbyMode )
		{
			// SteamVR's own standby for a device: not a "Turn off" (see EnterStandby).
			for ( const auto &tracker : trackers_ )
			{
				if ( tracker->DeviceIndex() == event.trackedDeviceIndex )
					tracker->NoteStandbyModeEvent();
			}
		}
		if ( event.eventType != vr::VREvent_Input_HapticVibration )
		{
			// Diagnostics (debug_log only): look for an event that marks a user "Turn off"
			// (see openvr_driver.h for names).
			DebugDriverLog( "diag: event type=%u device=%u age=%.3fs", event.eventType, event.trackedDeviceIndex,
				event.eventAgeSeconds );
			continue;
		}
		// A haptic pulse on a tracker means "identify": blink its LED.
		for ( const auto &tracker : trackers_ )
		{
			if ( tracker->HapticComponent() == event.data.hapticVibration.componentHandle )
			{
				control_.Request( tracker->SerialNumber(), "identify" );
				break;
			}
		}
	}

	// "Turn off" in SteamVR, once no standby event of SteamVR's own has cancelled it.
	for ( const auto &tracker : trackers_ )
	{
		if ( tracker->TakeDuePowerOff() )
			control_.Request( tracker->SerialNumber(), "power_off" );
	}

	if ( !receiver_ )
		return;
	// A tracker becomes a SteamVR device, named after its serial, when its first pose arrives.
	for ( auto &channel : receiver_->TakeNewChannels() )
	{
		auto tracker = std::make_unique<UtkWifiTrackerDevice>( channel, stale_timeout_seconds_, tuning_ );
		if ( !vr::VRServerDriverHost()->TrackedDeviceAdded(
				 tracker->SerialNumber().c_str(), vr::TrackedDeviceClass_GenericTracker, tracker.get() ) )
		{
			DriverLog( "TrackedDeviceAdded failed for %s", tracker->SerialNumber().c_str() );
			continue;
		}
		DriverLog( "registered %s with SteamVR", tracker->SerialNumber().c_str() );
		trackers_.push_back( std::move( tracker ) );
	}
}

bool UtkWifiDeviceProvider::ShouldBlockStandbyMode()
{
	return false;
}

void UtkWifiDeviceProvider::EnterStandby()
{
	DebugDriverLog( "diag: provider EnterStandby (system standby)" );
}

void UtkWifiDeviceProvider::LeaveStandby()
{
	DebugDriverLog( "diag: provider LeaveStandby (system standby)" );
}
