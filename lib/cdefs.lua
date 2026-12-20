-- Central FFI declarations. Requiring this module more than once is safe
-- because LuaJIT caches modules, and duplicate cdefs would error.
local ffi = require("ffi")

ffi.cdef[[
typedef int pid_t;
typedef long ssize_t;
typedef long time_t;
typedef unsigned int socklen_t;
typedef unsigned short sa_family_t;
typedef unsigned int uint32_t;
typedef unsigned short uint16_t;
typedef unsigned long size_t;
typedef unsigned char uint8_t;

struct timeval { long tv_sec; long tv_usec; };
struct timespec { long tv_sec; long tv_nsec; };
struct in_addr { uint32_t s_addr; };
struct sockaddr { sa_family_t sa_family; char sa_data[14]; };
struct sockaddr_in {
  sa_family_t sin_family;
  uint16_t sin_port;
  struct in_addr sin_addr;
  unsigned char sin_zero[8];
};
struct addrinfo {
  int ai_flags;
  int ai_family;
  int ai_socktype;
  int ai_protocol;
  socklen_t ai_addrlen;
  struct sockaddr *ai_addr;
  char *ai_canonname;
  struct addrinfo *ai_next;
};
struct pollfd { int fd; short events; short revents; };

int socket(int domain, int type, int protocol);
int connect(int sockfd, const struct sockaddr *addr, socklen_t addrlen);
int bind(int sockfd, const struct sockaddr *addr, socklen_t addrlen);
int listen(int sockfd, int backlog);
int accept(int sockfd, struct sockaddr *addr, socklen_t *addrlen);
int getsockname(int sockfd, struct sockaddr *addr, socklen_t *addrlen);
ssize_t send(int sockfd, const void *buf, size_t len, int flags);
ssize_t recv(int sockfd, void *buf, size_t len, int flags);
int shutdown(int sockfd, int how);
int close(int fd);
int setsockopt(int sockfd, int level, int optname, const void *optval, socklen_t optlen);
int getsockopt(int sockfd, int level, int optname, void *optval, socklen_t *optlen);
int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res);
void freeaddrinfo(struct addrinfo *res);
const char *gai_strerror(int errcode);
int inet_pton(int af, const char *src, void *dst);
int poll(struct pollfd *fds, unsigned long nfds, int timeout);
int fcntl(int fd, int cmd, int arg);
int flock(int fd, int operation);

struct stat { char opaque[256]; };
int stat(const char *path, struct stat *buf);
int mkdir(const char *pathname, unsigned int mode);
int unlink(const char *pathname);
int rename(const char *oldpath, const char *newpath);
char *getcwd(char *buf, size_t size);
char *realpath(const char *path, char *resolved_path);
int open(const char *pathname, int flags, unsigned int mode);
ssize_t read(int fd, void *buf, size_t count);
ssize_t write(int fd, const void *buf, size_t count);
int dup2(int oldfd, int newfd);
pid_t fork(void);
int execvp(const char *file, char *const argv[]);
int setpgid(pid_t pid, pid_t pgid);
pid_t waitpid(pid_t pid, int *status, int options);
int kill(pid_t pid, int sig);
void _exit(int status) __attribute__((noreturn));
int setenv(const char *name, const char *value, int overwrite);
int unsetenv(const char *name);
pid_t getpid(void);
pid_t getppid(void);
int isatty(int fd);
long lseek(int fd, long offset, int whence);
int ftruncate(int fd, long length);
int nanosleep(const struct timespec *req, struct timespec *rem);
int clock_gettime(int clk_id, struct timespec *tp);
const char *strerror(int errnum);
int chdir(const char *path);
typedef struct DIR DIR;
DIR *opendir(const char *name);
int closedir(DIR *dir);
struct dirent {
  unsigned long d_ino;
  long d_off;
  unsigned short d_reclen;
  unsigned char d_type;
  char d_name[256];
};
struct dirent *readdir(DIR *dir);
typedef void (*sighandler_t)(int);
sighandler_t signal(int signum, sighandler_t handler);
int siginterrupt(int sig, int flag);

typedef struct ssl_ctx_st SSL_CTX;
typedef struct ssl_st SSL;
typedef struct ssl_method_st SSL_METHOD;
typedef void (*SSL_verify_cb)(int, void *);

const SSL_METHOD *TLS_client_method(void);
const SSL_METHOD *TLS_server_method(void);
SSL_CTX *SSL_CTX_new(const SSL_METHOD *method);
void SSL_CTX_free(SSL_CTX *ctx);
int SSL_CTX_set_default_verify_paths(SSL_CTX *ctx);
int SSL_CTX_load_verify_locations(SSL_CTX *ctx, const char *CAfile, const char *CApath);
void SSL_CTX_set_verify(SSL_CTX *ctx, int mode, SSL_verify_cb verify_callback);
SSL *SSL_new(SSL_CTX *ctx);
void SSL_free(SSL *ssl);
int SSL_set_fd(SSL *ssl, int fd);
int SSL_connect(SSL *ssl);
int SSL_accept(SSL *ssl);
int SSL_read(SSL *ssl, void *buf, int num);
int SSL_write(SSL *ssl, const void *buf, int num);
int SSL_get_error(const SSL *ssl, int ret);
int SSL_shutdown(SSL *ssl);
long SSL_ctrl(SSL *ssl, int cmd, long larg, void *parg);
int SSL_set1_host(SSL *ssl, const char *hostname);
typedef struct x509_verify_param_st X509_VERIFY_PARAM;
X509_VERIFY_PARAM *SSL_get0_param(SSL *ssl);
int X509_VERIFY_PARAM_set1_ip_asc(X509_VERIFY_PARAM *param, const char *ipasc);
long SSL_get_verify_result(const SSL *ssl);
int SSL_CTX_use_certificate_chain_file(SSL_CTX *ctx, const char *file);
int SSL_CTX_use_PrivateKey_file(SSL_CTX *ctx, const char *file, int type);
int SSL_CTX_check_private_key(const SSL_CTX *ctx);
unsigned long ERR_get_error(void);
void ERR_error_string_n(unsigned long e, char *buf, size_t len);
const char *X509_verify_cert_error_string(long n);
]]

return ffi
