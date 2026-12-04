#include "control_requester.h"

#include "driverlog.h"

#include <cstring>

#if defined( _WIN32 )
#include <winsock2.h>
#include <ws2tcpip.h>
#endif

namespace
{
// One identify per press: Space Calibrator sends ~100 pulses over about half a second,
// and the service then blinks the LED for about 3 s (3 commands, 1 s apart).
constexpr auto kMergeWindow = std::chrono::seconds( 4 );
constexpr int kTimeoutMs = 1000;
} // namespace

ControlRequester::~ControlRequester()
{
	Stop();
}

void ControlRequester::Start( uint16_t control_api_port )
{
	std::lock_guard<std::mutex> lock( mutex_ );
	if ( running_ || control_api_port == 0 )
		return;
	port_ = control_api_port;
	stopping_ = false;
	running_ = true;
	worker_ = std::thread( &ControlRequester::WorkerThread, this );
}

void ControlRequester::Stop()
{
	{
		std::lock_guard<std::mutex> lock( mutex_ );
		if ( !running_ )
			return;
		stopping_ = true;
	}
	wake_.notify_all();
	if ( worker_.joinable() )
		worker_.join();
	std::lock_guard<std::mutex> lock( mutex_ );
	running_ = false;
	queue_.clear();
}

void ControlRequester::Request( const std::string &serial, const std::string &action )
{
	const auto now = std::chrono::steady_clock::now();
	{
		std::lock_guard<std::mutex> lock( mutex_ );
		if ( !running_ )
			return;
		const auto key = std::make_pair( serial, action );
		auto it = last_request_.find( key );
		if ( it != last_request_.end() && now - it->second < kMergeWindow )
			return;
		last_request_[key] = now;
		queue_.push_back( key );
	}
	wake_.notify_one();
}

void ControlRequester::WorkerThread()
{
#if defined( _WIN32 )
	WSADATA wsa_data{};
	const bool wsa_ok = WSAStartup( MAKEWORD( 2, 2 ), &wsa_data ) == 0;
#endif
	for ( ;; )
	{
		std::pair<std::string, std::string> request;
		{
			std::unique_lock<std::mutex> lock( mutex_ );
			wake_.wait( lock, [this] { return stopping_ || !queue_.empty(); } );
			if ( stopping_ )
				break;
			request = queue_.front();
			queue_.pop_front();
		}
		const std::string &serial = request.first;
		const std::string &action = request.second;
		std::string reply;
		if ( Send( serial, action, &reply ) )
			DriverLog( "%s %s requested: %s", serial.c_str(), action.c_str(), reply.c_str() );
		else
			DriverLog( "%s %s failed: %s", serial.c_str(), action.c_str(), reply.c_str() );
	}
#if defined( _WIN32 )
	if ( wsa_ok )
		WSACleanup();
#endif
}

bool ControlRequester::Send( const std::string &serial, const std::string &action, std::string *reply )
{
#if defined( _WIN32 )
	SOCKET sock = socket( AF_INET, SOCK_STREAM, IPPROTO_TCP );
	if ( sock == INVALID_SOCKET )
	{
		*reply = "socket() failed";
		return false;
	}
	DWORD timeout = kTimeoutMs;
	setsockopt( sock, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char *>( &timeout ), sizeof( timeout ) );
	setsockopt( sock, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char *>( &timeout ), sizeof( timeout ) );

	// Non-blocking connect with a timeout: the service may not be running.
	u_long non_blocking = 1;
	ioctlsocket( sock, FIONBIO, &non_blocking );
	sockaddr_in addr{};
	addr.sin_family = AF_INET;
	addr.sin_port = htons( port_ );
	inet_pton( AF_INET, "127.0.0.1", &addr.sin_addr );
	connect( sock, reinterpret_cast<const sockaddr *>( &addr ), sizeof( addr ) );
	fd_set writable;
	FD_ZERO( &writable );
	FD_SET( sock, &writable );
	fd_set failed;
	FD_ZERO( &failed );
	FD_SET( sock, &failed );
	timeval tv{ 0, kTimeoutMs * 1000 };
	const int ready = select( 0, nullptr, &writable, &failed, &tv );
	if ( ready <= 0 || FD_ISSET( sock, &failed ) )
	{
		closesocket( sock );
		*reply = "keepalive service control API not reachable";
		return false;
	}
	u_long blocking = 0;
	ioctlsocket( sock, FIONBIO, &blocking );

	const std::string request = "{\"action\":\"" + action + "\",\"serial\":\"" + serial + "\"}\n";
	if ( send( sock, request.c_str(), static_cast<int>( request.size() ), 0 ) != static_cast<int>( request.size() ) )
	{
		closesocket( sock );
		*reply = "send failed";
		return false;
	}
	char buffer[512];
	std::string response;
	for ( ;; )
	{
		const int received = recv( sock, buffer, sizeof( buffer ), 0 );
		if ( received <= 0 )
			break;
		response.append( buffer, static_cast<size_t>( received ) );
		if ( response.find( '\n' ) != std::string::npos || response.size() > 4096 )
			break;
	}
	closesocket( sock );
	while ( !response.empty() && ( response.back() == '\n' || response.back() == '\r' ) )
		response.pop_back();
	*reply = response.empty() ? std::string( "no reply" ) : response;
	std::string compact;
	for ( char ch : response )
	{
		if ( ch != ' ' )
			compact.push_back( ch );
	}
	return compact.find( "\"ok\":true" ) != std::string::npos;
#else
	( void )serial;
	( void )action;
	*reply = "not supported on this platform";
	return false;
#endif
}
