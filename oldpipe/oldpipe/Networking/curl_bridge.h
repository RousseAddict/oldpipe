#ifndef curl_bridge_h
#define curl_bridge_h

#include <stddef.h>

typedef void *CurlHandle;

typedef size_t (*CurlBridgeWriteFn)(const void *ptr, size_t size, size_t nmemb, void *userdata);
typedef int (*CurlBridgeProgressFn)(void *clientp,
                                    long long dltotal, long long dlnow,
                                    long long ultotal, long long ulnow);

void        curl_bridge_global_init(void);
CurlHandle  curl_bridge_init(void);
void        curl_bridge_cleanup(CurlHandle h);
void        curl_bridge_set_url(CurlHandle h, const char *url);
void        curl_bridge_set_ssl_noverify(CurlHandle h);
void        curl_bridge_set_follow_redirects(CurlHandle h);
void        curl_bridge_set_timeout(CurlHandle h, long secs);
/* Abort when the transfer averages under bytes_per_sec for secs seconds: a stall limit, as
   opposed to set_timeout's cap on the whole transfer. */
void        curl_bridge_set_low_speed(CurlHandle h, long bytes_per_sec, long secs);
void        curl_bridge_set_write_fn(CurlHandle h, CurlBridgeWriteFn fn, void *userdata);
void        curl_bridge_set_header_fn(CurlHandle h, CurlBridgeWriteFn fn, void *userdata);
void        curl_bridge_set_progress_fn(CurlHandle h, CurlBridgeProgressFn fn, void *clientp);
void        curl_bridge_add_header(CurlHandle h, const char *header);
void        curl_bridge_set_post_body(CurlHandle h, const char *body, long len);
void        curl_bridge_set_useragent(CurlHandle h, const char *ua);
/* Request a gzip body, inflated by libcurl before the write callback. Only for a transfer
   whose whole body goes to a parser: NOT for a ranged transfer, which checks the body length
   against the range it asked for, nor a proxied one, which forwards the server's headers. */
void        curl_bridge_set_accept_gzip(CurlHandle h);
int         curl_bridge_perform(CurlHandle h);
long        curl_bridge_response_code(CurlHandle h);
/* Phase timings of the last perform on this handle, in seconds (any may be NULL).
   connect == 0 && appconnect == 0 means the CONNECTION WAS REUSED out of the shared
   cache — which is the whole point of asking: a fresh TCP+TLS handshake costs 1-3s on
   an iPhone 4S, so "was it reused?" is the difference between a fast and a slow
   segment loop. */
void        curl_bridge_timing(CurlHandle h, double *namelookup, double *connect,
                               double *appconnect, double *total);
const char *curl_bridge_strerror(int code);

/* --- Why a connection was or was not reused ---
   The timings above say THAT a transfer opened a new connection; these say why. Watching
   turns on libcurl's verbose reports for this handle and keeps only a bitmask of the few that
   matter, so no text reaches Swift. Read the flags after perform. */
#define CURL_BRIDGE_CONN_REUSED      1   /* rode a connection out of the shared cache */
#define CURL_BRIDGE_CONN_DEAD        2   /* a cached connection was waiting but had died idle */
#define CURL_BRIDGE_CONN_KEPT        4   /* afterwards the connection went back to the cache */
#define CURL_BRIDGE_CONN_POOL_FULL   8   /* afterwards the cache was over its limit */
#define CURL_BRIDGE_CONN_SERVER_CLOSE 16 /* the server answered "Connection: close" */
void        curl_bridge_watch_connection(CurlHandle h);
long        curl_bridge_connection_flags(CurlHandle h);

/* --- Raw TLS socket (CONNECT_ONLY) — used by the Chromecast CASTV2 client ---
   Chromecast speaks a length-prefixed protobuf protocol over a raw TLS socket on
   port 8009. libcurl's CURLOPT_CONNECT_ONLY performs the TLS handshake (OpenSSL,
   speaks the modern ciphers iOS 6 Secure Transport can't) then hands us the socket
   for curl_easy_send / curl_easy_recv. All three must be driven from ONE thread —
   OpenSSL SSL_read/SSL_write on the same SSL object are not thread-safe. */

/* TLS-connect to host:port (no HTTP). Returns 0 on success, else a CURLcode. */
int         curl_bridge_connect_only(CurlHandle h, const char *host, long port);
/* Blocking send of the whole buffer. Returns bytes sent (== len) or -1 on error. */
long        curl_bridge_send(CurlHandle h, const void *buf, long len);
/* Recv up to len bytes, waiting at most timeout_ms for readability.
   Returns >0 bytes read, 0 on timeout (no data), -1 on error/closed. */
long        curl_bridge_recv(CurlHandle h, void *buf, long len, long timeout_ms);

/* --- Loopback probe — StreamProxy checks its own listener on returning to the foreground ---
   Sends a request to 127.0.0.1:port and waits up to timeout_ms per step for any reply.
   Returns 1 answered, 0 refused or silent, -1 no socket to probe with (no verdict). */
int         curl_bridge_loopback_answers(unsigned short port, long timeout_ms);

/* Not curl: the app's resident memory in bytes, for the player stats overlay. Here only
   because this header is already bridged to Swift. 0 if the kernel refuses. */
unsigned long long oldpipe_resident_bytes(void);

#endif
