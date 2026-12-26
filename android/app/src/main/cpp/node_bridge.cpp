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
  if (chdir(data.c_str()) != 0) {
    LOGE("chdir to data dir failed");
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
