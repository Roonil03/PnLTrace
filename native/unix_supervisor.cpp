// POSIX process-group supervision. The anchor stays alive until cleanup, so a
// delayed output read never requires looking up an exited/reusable kernel PID.
#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <iostream>
#include <poll.h>
#include <stdexcept>
#include <string>
#include <sys/wait.h>
#include <unistd.h>
#include <vector>

using Clock = std::chrono::steady_clock;
using Deadline = Clock::time_point;

static void check(bool success, const char* operation) {
  if (!success) throw std::runtime_error(std::string(operation) + ": " + std::strerror(errno));
}

struct Pipe {
  int read = -1, write = -1;
  Pipe() {
    int fds[2];
    check(pipe(fds) == 0, "pipe");
    read = fds[0]; write = fds[1];
    check(fcntl(read, F_SETFD, FD_CLOEXEC) != -1 &&
          fcntl(write, F_SETFD, FD_CLOEXEC) != -1, "close-on-exec");
  }
  static void close_fd(int& fd) { if (fd != -1) { close(fd); fd = -1; } }
  ~Pipe() { close_fd(read); close_fd(write); }
};

static int remaining(Deadline deadline) {
  auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - Clock::now()).count();
  return static_cast<int>(std::max<int64_t>(0, ms));
}

static bool command(const char* expected) {
  auto deadline = Clock::now() + std::chrono::seconds(15);
  std::string line;
  while (remaining(deadline) > 0 && line.size() < 16) {
    pollfd fd{STDIN_FILENO, POLLIN, 0};
    int ready = poll(&fd, 1, remaining(deadline));
    if (ready < 0 && errno == EINTR) continue;
    if (ready <= 0) return false;
    char byte;
    auto count = read(STDIN_FILENO, &byte, 1);
    if (count < 0 && errno == EINTR) continue;
    if (count != 1) return false;
    if (byte == '\n') return line == expected;
    line += byte;
  }
  return false;
}

static bool send(const std::string& frame) {
  std::cout << frame << std::endl;
  return std::cout.good() && command("ack");
}

static std::string base64(const unsigned char* data, size_t size) {
  static const char* alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string encoded;
  encoded.reserve((size + 2) / 3 * 4);
  for (size_t i = 0; i < size; i += 3) {
    uint32_t bits = static_cast<uint32_t>(data[i]) << 16;
    if (i + 1 < size) bits |= static_cast<uint32_t>(data[i + 1]) << 8;
    if (i + 2 < size) bits |= data[i + 2];
    encoded += alphabet[(bits >> 18) & 63]; encoded += alphabet[(bits >> 12) & 63];
    encoded += i + 1 < size ? alphabet[(bits >> 6) & 63] : '=';
    encoded += i + 2 < size ? alphabet[bits & 63] : '=';
  }
  return encoded;
}

static void anchor(Pipe& output, Pipe& result, Pipe& lifetime, const char* kernel, const char* input) {
  // Close the caller's private transport. Only the supervisor can send frames.
  close(STDIN_FILENO); close(STDOUT_FILENO);
  Pipe::close_fd(output.read); Pipe::close_fd(result.read); Pipe::close_fd(lifetime.write);
  if (setpgid(0, 0) != 0) _exit(1);
  pid_t child = fork();
  if (child < 0) _exit(1);
  if (child == 0) {
    int null_input = open("/dev/null", O_RDONLY);
    if (null_input < 0 || dup2(null_input, STDIN_FILENO) < 0 ||
        dup2(output.write, STDOUT_FILENO) < 0) _exit(127);
    // dup2 may receive the same descriptor after closing standard handles.
    if (fcntl(STDIN_FILENO, F_SETFD, 0) < 0 || fcntl(STDOUT_FILENO, F_SETFD, 0) < 0) _exit(127);
    if (null_input > STDERR_FILENO) close(null_input);
    close(output.write); close(result.write); close(lifetime.read);
    signal(SIGPIPE, SIG_DFL);
    char* args[] = {const_cast<char*>(kernel), const_cast<char*>(input), nullptr};
    execv(kernel, args);
    _exit(127);
  }
  Pipe::close_fd(output.write);
  bool reported = false;
  for (;;) {
    int status = 0;
    pid_t exited = waitpid(child, &status, WNOHANG);
    if (!reported && exited == child) {
      // A small atomic message; the anchor remains alive after this write.
      if (write(result.write, &status, sizeof(status)) != static_cast<ssize_t>(sizeof(status))) _exit(1);
      Pipe::close_fd(result.write); reported = true;
    }
    pollfd fd{lifetime.read, POLLIN, 0};
    int ready = poll(&fd, 1, 5);
    if (ready < 0 && errno == EINTR) continue;
    // The owner disappearing also cancels the entire group.
    if (ready != 0) { kill(-getpid(), SIGKILL); _exit(1); }
  }
}

struct Group {
  pid_t pid = -1;
  void stop() {
    if (pid == -1) return;
    // Never reap the anchor before signalling: its unreaped PID reserves the
    // group identity even on an unexpected early anchor failure.
    kill(-pid, SIGKILL);
    kill(pid, SIGKILL); // Also cover an anchor that failed before setpgid.
    int status;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    pid = -1;
  }
  ~Group() { stop(); }
};

static int run(const char* kernel, const char* input, int timeout, size_t maximum) {
  std::cout << "pnltrace-ready" << std::endl;
  if (!std::cout.good() || !command("start")) return 1;
  Pipe output, result, lifetime;
  Group group;
  auto deadline = Clock::now() + std::chrono::milliseconds(timeout);
  group.pid = fork();
  check(group.pid >= 0, "fork");
  if (group.pid == 0) anchor(output, result, lifetime, kernel, input);
  // Both sides establish the group, eliminating the launch/cleanup race.
  if (setpgid(group.pid, group.pid) != 0 && errno != EACCES) check(false, "setpgid");
  Pipe::close_fd(output.write); Pipe::close_fd(result.write); Pipe::close_fd(lifetime.read);
  check(fcntl(output.read, F_SETFL, O_NONBLOCK) != -1, "nonblocking output");
  std::array<unsigned char, 8192> buffer{};
  std::vector<unsigned char> bytes;
  bool eof = false, exited = false;
  int status = 0;
  std::string outcome;
  while (true) {
    if (Clock::now() >= deadline) { outcome = "timeout"; break; }
    pollfd fds[] = {{STDIN_FILENO, POLLIN, 0}, {eof ? -1 : output.read, POLLIN, 0},
                    {exited ? -1 : result.read, POLLIN, 0}};
    int ready = poll(fds, 3, std::min(remaining(deadline), 10));
    if (ready < 0 && errno == EINTR) continue;
    check(ready >= 0, "poll");
    if (fds[0].revents != 0) return 1; // EOF or unexpected command cancels.
    if (!eof && fds[1].revents != 0) {
      auto count = read(output.read, buffer.data(), buffer.size());
      if (count == 0) eof = true;
      else if (count > 0) {
        if (static_cast<size_t>(count) > maximum - bytes.size()) { outcome = "limit"; break; }
        bytes.insert(bytes.end(), buffer.begin(), buffer.begin() + count);
      } else if (errno != EINTR && errno != EAGAIN) check(false, "read output");
    }
    if (!exited && fds[2].revents != 0) {
      auto count = read(result.read, &status, sizeof(status));
      check(count == static_cast<ssize_t>(sizeof(status)), "read kernel status");
      exited = true;
    }
    // stdout EOF is required as well as the direct child's status. Any worker
    // still doing work after closing stdout is stopped before returning.
    if (exited && eof) break;
  }
  group.stop();
  if (!outcome.empty()) return send(outcome) ? 0 : 1;
  int code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
  if (code == 0) {
    for (size_t at = 0; at < bytes.size(); at += buffer.size()) {
      size_t count = std::min(buffer.size(), bytes.size() - at);
      if (!send("data:" + base64(bytes.data() + at, count))) return 1;
    }
  }
  return send("exit:" + std::to_string(code)) ? 0 : 1;
}

int main(int argc, char** argv) {
  signal(SIGPIPE, SIG_IGN);
  try {
    if (argc != 5) throw std::runtime_error("invalid arguments");
    auto timeout = std::stoll(argv[3]), maximum = std::stoll(argv[4]);
    if (timeout < 1 || timeout > INT32_MAX || maximum < 1 || maximum > INT32_MAX)
      throw std::runtime_error("invalid limits");
    return run(argv[1], argv[2], static_cast<int>(timeout), static_cast<size_t>(maximum));
  } catch (const std::exception& error) {
    std::cerr << "pnltrace kernel transport: " << error.what() << std::endl;
    return 1;
  }
}
