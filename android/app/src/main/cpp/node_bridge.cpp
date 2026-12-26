// JNI bridge: start embedded Node (digidem nodejs-mobile libnode) in the
// :node process. Blocks until Node exits; NodeService runs it on a thread
// and polls the port file host_runner.js writes (ONLY_PORT_FILE).
// Switching sources / recovering from a crash = kill the :node process
// (Node can start only once per process) and bind a fresh one.
#include <jni.h>
#include <android/log.h>
#include <cstdlib>
#include <cstring>
#include <string>
#include <fcntl.h>
#include <unistd.h>
#include <vector>

// Declared instead of including node.h so the build needs no headers
// from the libnode zip. Symbol: _ZN4node5StartEiPPc (verified in the
// pinned 24.24.0-0 libnode.so dynamic symbol table).
namespace node {
int Start(int argc, char* argv[]);
}

#define LOG_TAG "OnlyNodeBridge"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

static std::string toStdString(JNIEnv* env, jstring s) {
  if (!s) return "";
  const char* chars = env->GetStringUTFChars(s, nullptr);
  std::string out = chars ? chars : "";
  if (chars) env->ReleaseStringUTFChars(s, chars);
  return out;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_onlyyingshi_only_1yingshi_NodeBridge_nativeStartNode(
    JNIEnv* env, jobject /*thiz*/, jstring host_runner, jstring bundle_path,
    jstring data_dir, jstring tmp_dir, jstring port_file) {
  const std::string runner = toStdString(env, host_runner);
  const std::string bundle = toStdString(env, bundle_path);
  const std::string data = toStdString(env, data_dir);
  const std::string tmp = toStdString(env, tmp_dir);
  const std::string port = toStdString(env, port_file);

  // Environment must be set before node::Start (read once at bootstrap).
  // Android has no /tmp and no usable HOME; see digidem EMBEDDING.md.
  setenv("TMPDIR", tmp.c_str(), 1);
  setenv("HOME", data.c_str(), 1);
  setenv("ONLY_DATA_DIR", data.c_str(), 1);
  setenv("ONLY_PORT_FILE", port.c_str(), 1);
  setenv("NODE_COMPILE_CACHE", (tmp + "/node-compile-cache").c_str(), 1);
  setenv("NODE_COMPILE_CACHE_PORTABLE", "1", 1);
  // Cap V8 heap: low-end TV boxes OOM-kill the whole process otherwise.
  setenv("NODE_OPTIONS", "--max-old-space-size-percentage=50", 1);
  // Android has no /etc/ssl/certs for Node's TLS verifier; Dart drops
  // a CA bundle in the data dir before start (see lib/main.dart).
  const std::string ca_path = data + "/ca-certificates.crt";
  if (access(ca_path.c_str(), F_OK) == 0) {
    setenv("NODE_EXTRA_CA_CERTS", ca_path.c_str(), 1);
  }
  if (chdir(data.c_str()) != 0) {
    LOGE("chdir to data dir failed");
  }
  // Capture Node stdout/stderr to <data>/node.log: on Android there is
  // no pipe back to Dart, so without this a bundle throw / process.exit
  // is invisible and the UI can only show a bare exit code. NodeService
  // reads the tail of this file into the error detail on failure.
  // ONLY_ERROR_FILE lets host_runner.js write the full stack there too.
  const std::string log_path = data + "/node.log";
  setenv("ONLY_ERROR_FILE", log_path.c_str(), 1);
  const int log_fd = open(log_path.c_str(), O_WRONLY | O_CREAT | O_APPEND, 0600);
  if (log_fd >= 0) {
    dup2(log_fd, STDOUT_FILENO);
    dup2(log_fd, STDERR_FILENO);
    if (log_fd > STDERR_FILENO) close(log_fd);
    setvbuf(stdout, nullptr, _IOLBF, 0);
    setvbuf(stderr, nullptr, _IONBF, 0);
  } else {
    LOGE("open node.log failed");
  }

  std::vector<std::string> args = {"node", runner, bundle};
  std::vector<char*> argv;
  argv.reserve(args.size());
  for (auto& a : args) argv.push_back(a.data());

  LOGI("starting embedded node");
  const int code = node::Start(static_cast<int>(argv.size()), argv.data());
  LOGI("embedded node exited: %d", code);
  return code;
}
