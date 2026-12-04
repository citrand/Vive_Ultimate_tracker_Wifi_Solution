#pragma once

#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

struct UtkWifiPose
{
	double x = 0.0;
	double y = 0.0;
	double z = 0.0;
	double qx = 0.0;
	double qy = 0.0;
	double qz = 0.0;
	double qw = 1.0;
	double vx = 0.0;
	double vy = 0.0;
	double vz = 0.0;
	double wx = 0.0;
	double wy = 0.0;
	double wz = 0.0;
	int pose_status = 3;
	uint8_t seq = 0;
	uint64_t source_time_ns = 0;
	uint64_t pc_estimated_pose_time_ns = 0;
	uint64_t device_time_ticks = 0;
	uint16_t device_time = 0;
	std::chrono::steady_clock::time_point received_at = std::chrono::steady_clock::time_point::min();
	std::chrono::steady_clock::time_point estimated_pose_at = std::chrono::steady_clock::time_point::min();
};

// Latest data of one physical tracker, keyed by its serial number.
class TrackerChannel
{
public:
	explicit TrackerChannel( std::string serial ) : serial_( std::move( serial ) ) {}

	const std::string &Serial() const { return serial_; }
	UtkWifiPose Latest() const;
	uint64_t ReceivedCount() const;
	// Latest battery level from "UTKB" packets, 0-100, or -1 before the first one.
	int BatteryPercent() const;
	bool BatteryCharging() const;

	// Called by the UDP receiver thread.
	uint64_t StorePose( const UtkWifiPose &pose );
	void StoreBattery( int percent, bool charging );

private:
	const std::string serial_;
	mutable std::mutex mutex_;
	UtkWifiPose latest_;
	std::atomic<uint64_t> received_count_{ 0 };
	std::atomic<int> battery_percent_{ -1 };
	std::atomic<bool> battery_charging_{ false };
};

// One UDP socket for all trackers. The server wraps every packet in a "UTKS"
// envelope carrying the tracker serial; packets are routed to the channel of
// that serial, and a channel is created the first time a serial sends a pose.
class UdpPoseReceiver
{
public:
	// Version of the UTKS envelope this driver understands.
	static constexpr uint8_t kSerialEnvelopeVersion = 1;

	UdpPoseReceiver() = default;
	~UdpPoseReceiver();

	bool Start( const std::string &bind_host, uint16_t port, size_t max_trackers );
	void Stop();
	bool IsRunning() const;
	// Channels created since the previous call, in arrival order.
	std::vector<std::shared_ptr<TrackerChannel>> TakeNewChannels();

private:
	void ThreadMain( std::string bind_host, uint16_t port );
	void HandlePacket( const char *data, size_t size );
	std::shared_ptr<TrackerChannel> FindChannel( const std::string &serial, bool create );
	void StoreBattery( const std::string &serial, int percent, bool charging );
	static bool ParseBatteryPacket( const char *data, size_t size, int *percent, bool *charging );
	static bool ParsePosePacket( const char *data, size_t size, UtkWifiPose *pose );
	static bool ParsePoseBinary( const char *data, size_t size, UtkWifiPose *pose );
	static bool ParsePoseJson( const std::string &json, UtkWifiPose *pose );
	static bool ExtractDoubleNeedle( const std::string &json, const char *needle, double *value );
	static bool ExtractIntNeedle( const std::string &json, const char *needle, int *value );
	static bool ExtractUInt64Needle( const std::string &json, const char *needle, uint64_t *value );

	std::mutex channels_mutex_;
	std::map<std::string, std::shared_ptr<TrackerChannel>> channels_;
	std::vector<std::shared_ptr<TrackerChannel>> new_channels_;
	// Battery that arrived before the tracker's first pose (serial -> percent, charging).
	std::map<std::string, std::pair<int, bool>> early_battery_;
	size_t max_trackers_ = 16;
	std::atomic<bool> running_{ false };
	std::thread thread_;
	// One-time warnings, touched only by the receiver thread.
	bool logged_unwrapped_packet_ = false;
	bool logged_unknown_envelope_version_ = false;
	bool logged_tracker_limit_ = false;
};
