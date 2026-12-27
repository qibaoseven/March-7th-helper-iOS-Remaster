#ifndef M7A_PYBRIDGE_H
#define M7A_PYBRIDGE_H

#ifdef __cplusplus
extern "C" {
#endif

/// 初始化嵌入式 CPython 解释器。
/// home: python-runtime 根目录（App 内资源，只读）
/// searchPaths: 冒号分隔的 sys.path 列表
/// bootstrapFile: m7a-src/m7a_ios.py 的绝对路径
/// 返回 0 成功，-1 失败（错误信息通过 m7a_py_last_error 获取）。
int m7a_py_init(const char* home, const char* searchPaths, const char* bootstrapFile);

/// 调用 m7a_ios.call(json_payload)，payload 形如 {"func":"bootstrap","args":{}}。
/// 返回的字符串由调用方使用 m7a_py_free 释放；失败返回 NULL。
char* m7a_py_call(const char* payloadJson);

/// 释放 m7a_py_call 返回的字符串。
void m7a_py_free(char* ptr);

/// 最近一次 C 侧错误信息（UTF-8，静态缓冲区）。
const char* m7a_py_last_error(void);

#ifdef __cplusplus
}
#endif

#endif
