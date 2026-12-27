#include "PyBridge.h"

#define PY_SSIZE_T_CLEAN
#include <Python.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static char g_last_error[4096] = "";

static void m7a_trace(const char* msg) {
    const char* path = getenv("M7A_TRACE_FILE");
    if (path && *path) {
        FILE* f = fopen(path, "a");
        if (f) {
            fprintf(f, "[pybridge] %s\n", msg ? msg : "(null)");
            fflush(f);
            fclose(f);
        }
    }
    fprintf(stderr, "[pybridge] %s\n", msg ? msg : "(null)");
    fflush(stderr);
}

static void m7a_set_error(const char* msg) {
    if (!msg) msg = "unknown python error";
    snprintf(g_last_error, sizeof(g_last_error), "%s", msg);
}

const char* m7a_py_last_error(void) {
    return g_last_error;
}

static void capture_python_error(void) {
    if (!PyErr_Occurred()) {
        m7a_set_error("unknown Python error");
        return;
    }
    PyObject *type = NULL, *value = NULL, *tb = NULL;
    PyErr_Fetch(&type, &value, &tb);
    PyErr_NormalizeException(&type, &value, &tb);
    g_last_error[0] = '\0';
    if (type) {
        PyObject* s = PyObject_Str(type);
        if (s) {
            const char* c = PyUnicode_AsUTF8(s);
            if (c) snprintf(g_last_error, sizeof(g_last_error), "%s", c);
            Py_DECREF(s);
        }
        Py_DECREF(type);
    }
    if (value) {
        PyObject* s = PyObject_Str(value);
        if (s) {
            const char* c = PyUnicode_AsUTF8(s);
            if (c) {
                size_t cur = strlen(g_last_error);
                snprintf(g_last_error + cur, sizeof(g_last_error) - cur, ": %s", c);
            }
            Py_DECREF(s);
        }
        Py_DECREF(value);
    }
    Py_XDECREF(tb);
}

int m7a_py_init(const char* home, const char* searchPaths, const char* bootstrapFile) {
    m7a_trace("m7a_py_init enter");
    if (Py_IsInitialized()) return 0;

    PyStatus status;
    PyConfig config;
    PyConfig_InitPythonConfig(&config);
    m7a_trace("PyConfig_InitPythonConfig done");

    config.isolated = 1;
    config.use_environment = 0;
    config.site_import = 0;
    config.write_bytecode = 0;
    config.parse_argv = 0;
    config.install_signal_handlers = 0;
    config.user_site_directory = 0;

    if (home && *home) {
        status = PyConfig_SetBytesString(&config, &config.home, home);
        if (PyStatus_Exception(status)) goto fail;
    }
    status = PyConfig_SetBytesString(&config, &config.program_name, "python3");
    if (PyStatus_Exception(status)) goto fail;

    config.module_search_paths_set = 1;
    if (searchPaths && *searchPaths) {
        char* copy = strdup(searchPaths);
        if (!copy) {
            m7a_set_error("out of memory");
            PyConfig_Clear(&config);
            return -1;
        }
        char* save = NULL;
        for (char* item = strtok_r(copy, ":", &save); item; item = strtok_r(NULL, ":", &save)) {
            if (!*item) continue;
            PyObject* w = PyUnicode_DecodeFSDefault(item);
            if (!w) continue;
            wchar_t* ws = PyUnicode_AsWideCharString(w, NULL);
            Py_DECREF(w);
            if (ws) {
                status = PyWideStringList_Append(&config.module_search_paths, ws);
                PyMem_Free(ws);
                if (PyStatus_Exception(status)) {
                    free(copy);
                    goto fail;
                }
            }
        }
        free(copy);
    }

    m7a_trace("calling Py_InitializeFromConfig");
    status = Py_InitializeFromConfig(&config);
    m7a_trace("Py_InitializeFromConfig returned");
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) {
        if (status.err_msg) {
            m7a_set_error(status.err_msg);
            m7a_trace(status.err_msg);
        } else {
            m7a_set_error("Py_InitializeFromConfig failed");
        }
        return -1;
    }
    m7a_trace("Py_InitializeFromConfig OK");

    if (bootstrapFile && *bootstrapFile) {
        m7a_trace("opening bootstrap file");
        FILE* fp = fopen(bootstrapFile, "r");
        if (!fp) {
            snprintf(g_last_error, sizeof(g_last_error), "cannot open bootstrap file: %s", bootstrapFile);
            m7a_trace(g_last_error);
            return -1;
        }
        m7a_trace("running bootstrap file via PyRun_FileExFlags");
        PyObject* main_mod = PyImport_AddModule("__main__");
        PyObject* globals = PyModule_GetDict(main_mod);
        PyObject* result = PyRun_FileExFlags(fp, bootstrapFile, Py_file_input, globals, globals, 1, NULL);
        m7a_trace("PyRun_FileExFlags returned");
        if (!result) {
            capture_python_error();
            m7a_trace(g_last_error);
            return -1;
        }
        Py_DECREF(result);
    }
    m7a_trace("m7a_py_init complete");
    return 0;

fail:
    if (status.err_msg) {
        m7a_set_error(status.err_msg);
        m7a_trace(status.err_msg);
    } else {
        m7a_set_error("failed to configure embedded Python");
    }
    PyConfig_Clear(&config);
    return -1;
}

char* m7a_py_call(const char* payloadJson) {
    m7a_trace("m7a_py_call enter");
    if (!Py_IsInitialized()) {
        m7a_set_error("python runtime is not initialized");
        return NULL;
    }
    if (!payloadJson) payloadJson = "{}";

    PyGILState_STATE gil = PyGILState_Ensure();
    m7a_trace("importing m7a_ios");
    PyObject* mod = PyImport_ImportModule("m7a_ios");
    if (!mod) {
        capture_python_error();
        m7a_trace(g_last_error);
        PyGILState_Release(gil);
        return NULL;
    }
    m7a_trace("m7a_ios imported");
    PyObject* fn = PyObject_GetAttrString(mod, "call");
    Py_DECREF(mod);
    if (!fn || !PyCallable_Check(fn)) {
        Py_XDECREF(fn);
        m7a_set_error("m7a_ios.call is missing or not callable");
        PyGILState_Release(gil);
        return NULL;
    }
    m7a_trace("calling m7a_ios.call");
    PyObject* res = PyObject_CallFunction(fn, "s", payloadJson);
    Py_DECREF(fn);
    if (!res) {
        capture_python_error();
        m7a_trace(g_last_error);
        PyGILState_Release(gil);
        return NULL;
    }
    m7a_trace("m7a_ios.call returned");
    const char* utf8 = PyUnicode_AsUTF8(res);
    char* out = NULL;
    if (utf8) {
        out = strdup(utf8);
    } else {
        capture_python_error();
    }
    Py_DECREF(res);
    PyGILState_Release(gil);
    return out;
}

void m7a_py_free(char* ptr) {
    free(ptr);
}
