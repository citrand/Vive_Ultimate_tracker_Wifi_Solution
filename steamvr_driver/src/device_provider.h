#pragma once

#include "control_requester.h"
#include "openvr_driver.h"
#include "tracker_device_driver.h"
#include "udp_pose_receiver.h"

#include <memory>
#include <string>
#include <vector>

class UtkWifiDeviceProvider : public vr::IServerTrackedDeviceProvider
{
public:
	vr::EVRInitError Init( vr::IVRDriverContext *driver_context ) override;
	void Cleanup() override;
	const char *const *GetInterfaceVersions() override;
	void RunFrame() override;
	bool ShouldBlockStandbyMode() override;
	void EnterStandby() override;
	void LeaveStandby() override;

private:
	// One UDP port for all trackers; each tracker serial becomes one SteamVR device
	// the first time it sends a pose. SteamVR cannot remove devices mid-session, so
	// a tracker that goes away stays as a disconnected device and comes back to it.
	std::unique_ptr<UdpPoseReceiver> receiver_;
	std::vector<std::unique_ptr<UtkWifiTrackerDevice>> trackers_;
	ControlRequester control_;
	double stale_timeout_seconds_ = 2.0;
	UtkWifiTrackerTuning tuning_;
};
