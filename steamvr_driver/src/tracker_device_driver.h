#pragma once

#include "openvr_driver.h"
#include "udp_pose_receiver.h"

#include <atomic>
#include <chrono>
#include <cstdint>
#include <memory>
#include <string>
#include <thread>

struct UtkWifiTrackerTuning
{
	bool prediction_enabled = false;
	bool smoothing_enabled = true;
	bool status_hysteresis_enabled = true;
	bool hold_uses_last_raw_valid_pose = true;
	bool require_status2_for_recovery = true;
	double position_prediction_max_seconds = 0.035;
	double rotation_prediction_max_seconds = 0.035;
	double prediction_deadband_seconds = 0.004;
	double max_prediction_velocity_mps = 8.0;
	double max_prediction_angular_velocity_radps = 20.0;
	double position_filter_min_alpha = 0.35;
	double position_filter_max_alpha = 0.92;
	double position_filter_velocity_scale = 1.6;
	double rotation_filter_min_alpha = 0.45;
	double rotation_filter_max_alpha = 0.95;
	double rotation_filter_angular_scale = 5.0;
	double hold_timeout_seconds = 0.060;
	uint32_t valid_enter_frames = 2;
	uint32_t recovery_enter_frames = 4;
	uint32_t invalid_enter_frames = 12;
	bool status4_requires_motion = true;
	double status4_motion_epsilon_mps = 0.050;
	double status4_position_epsilon_m = 0.002;
	double valid_pose_max_age_seconds = 0.100;
	double estimated_pose_time_max_age_seconds = 0.050;
	double pose_time_offset_min_seconds = -0.02;
	double pose_time_offset_max_seconds = 0.05;
	// No UDP pose for this long -> report the device as disconnected to SteamVR.
	double disconnect_timeout_seconds = 5.0;
};

enum class UtkWifiTrackingState
{
	Invalid,
	Recovering,
	Valid,
	Hold,
};

class UtkWifiTrackerDevice : public vr::ITrackedDeviceServerDriver
{
public:
	// The device is named after the tracker serial its channel carries.
	UtkWifiTrackerDevice( std::shared_ptr<TrackerChannel> channel, double stale_timeout_seconds, UtkWifiTrackerTuning tuning );

	vr::EVRInitError Activate( uint32_t object_id ) override;
	void Deactivate() override;
	void EnterStandby() override;
	void *GetComponent( const char *component_name_and_version ) override;
	void DebugRequest( const char *request, char *response_buffer, uint32_t response_buffer_size ) override;
	vr::DriverPose_t GetPose() override;

	const std::string &SerialNumber() const;
	// "/output/haptic": SteamVR sends identify requests (e.g. Space Calibrator) here.
	vr::VRInputComponentHandle_t HapticComponent() const { return haptic_component_; }
	// True while UDP poses keep arriving within disconnect_timeout_seconds.
	bool IsLinkAlive() const;
	vr::TrackedDeviceIndex_t DeviceIndex() const { return device_index_; }

	// SteamVR "Turn off" calls EnterStandby, but SteamVR also calls it on its own (seen once,
	// 0.1 s after a device was added). A power off is therefore only confirmed when the call
	// is not right after activation and no VREvent_EnterStandbyMode for this device arrives
	// around it; the provider reports those events and sends confirmed power offs.
	void NoteStandbyModeEvent();
	// True once, when a pending power off has waited out its confirmation delay.
	bool TakeDuePowerOff();

private:
	bool LinkAliveFor( const UtkWifiPose &pose ) const;
	void ResetTrackingState();
	void PoseUpdateThread();
	void UpdateBatteryProperties();
	bool PoseIsFreshAndValid( const UtkWifiPose &pose ) const;
	bool Status4LooksOpticalLost( const UtkWifiPose &pose ) const;
	bool PoseIsFreshEnoughForHold( const UtkWifiPose &pose ) const;
	bool UpdateTrackingHysteresis( const UtkWifiPose &pose, bool raw_pose_valid );
	const char *TrackingStateName() const;
	void RememberRawValidPose( const UtkWifiPose &pose );
	void ApplyPoseConditioner( uint64_t received_count, const UtkWifiPose &pose, double position[3], double *qx, double *qy, double *qz, double *qw );

	std::shared_ptr<TrackerChannel> channel_;
	double stale_timeout_seconds_ = 2.0;
	UtkWifiTrackerTuning tuning_;
	std::atomic<bool> active_{ false };
	std::thread pose_thread_;
	vr::TrackedDeviceIndex_t device_index_ = vr::k_unTrackedDeviceIndexInvalid;
	// When Activate ran, to tell SteamVR's automatic standby from a user power off.
	std::chrono::steady_clock::time_point activated_at_ = std::chrono::steady_clock::time_point::min();
	// steady_clock nanoseconds; 0 = none. Written by EnterStandby, read by RunFrame.
	std::atomic<int64_t> power_off_due_ns_{ 0 };
	std::atomic<int64_t> last_standby_event_ns_{ 0 };
	vr::VRInputComponentHandle_t haptic_component_ = vr::k_ulInvalidInputComponentHandle;
	std::string serial_number_;
	bool has_reported_link_state_ = false;
	bool last_link_alive_ = false;
	bool has_reported_pose_state_ = false;
	bool last_pose_valid_ = false;
	bool tracking_valid_ = false;
	bool has_had_valid_tracking_ = false;
	UtkWifiTrackingState tracking_state_ = UtkWifiTrackingState::Invalid;
	UtkWifiTrackingState last_logged_tracking_state_ = UtkWifiTrackingState::Invalid;
	uint32_t consecutive_valid_count_ = 0;
	uint32_t consecutive_invalid_count_ = 0;
	uint64_t pose_offset_log_tick_ = 0;
	uint64_t pose_telemetry_log_tick_ = 0;
	int reported_battery_percent_ = -1;
	bool reported_battery_charging_ = false;
	std::chrono::steady_clock::time_point last_raw_valid_at_ = std::chrono::steady_clock::time_point::min();
	bool has_last_raw_valid_pose_ = false;
	UtkWifiPose last_raw_valid_pose_;
	bool filter_initialized_ = false;
	uint64_t filter_received_count_ = 0;
	double filtered_position_[3] = { 0.0, 0.0, 0.0 };
	double filtered_qx_ = 0.0;
	double filtered_qy_ = 0.0;
	double filtered_qz_ = 0.0;
	double filtered_qw_ = 1.0;
	mutable bool has_status4_previous_position_ = false;
	mutable double status4_previous_position_[3] = { 0.0, 0.0, 0.0 };
	mutable std::chrono::steady_clock::time_point last_status4_received_at_ = std::chrono::steady_clock::time_point::min();
	mutable bool last_status4_lost_ = false;
};
