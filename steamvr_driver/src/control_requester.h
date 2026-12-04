#pragma once

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <utility>

// Sends one-shot commands for a tracker ("identify": blink its LED, "power_off") to the
// keepalive service's localhost control API, which knows trackers by serial.
// SteamVR turns "identify" requests such as Space Calibrator's into haptic pulses,
// often a hundred in a row, so requests for one tracker and action are merged for 4 seconds.
// The TCP round trip runs on a worker thread so RunFrame never waits on the network.
class ControlRequester
{
public:
	~ControlRequester();

	void Start( uint16_t control_api_port );
	void Stop();
	// Queues a request unless the same one for this serial was queued recently.
	void Request( const std::string &serial, const std::string &action );

private:
	void WorkerThread();
	bool Send( const std::string &serial, const std::string &action, std::string *reply );

	uint16_t port_ = 0;
	std::thread worker_;
	std::mutex mutex_;
	std::condition_variable wake_;
	// (serial, action)
	std::deque<std::pair<std::string, std::string>> queue_;
	std::map<std::pair<std::string, std::string>, std::chrono::steady_clock::time_point> last_request_;
	bool stopping_ = false;
	bool running_ = false;
};
