#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <initguid.h>
#include <fwpmu.h>
#include <iphlpapi.h>
#include <bcrypt.h>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <string>

namespace {
constexpr GUID SublayerKey{0x925079bd, 0x00a1, 0x493b, {0x8e, 0x01, 0xd7, 0x1d, 0x27, 0x56, 0x71, 0x00}};
const GUID Layers[] = {FWPM_LAYER_ALE_AUTH_CONNECT_V4, FWPM_LAYER_ALE_AUTH_CONNECT_V6,
                       FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V4, FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V6};

struct Failure { const char* operation; DWORD code; };

void Check(DWORD code, const char* operation) {
    if (code != ERROR_SUCCESS) throw Failure{operation, code};
}

void Require(BOOL success, const char* operation) {
    if (!success) throw Failure{operation, GetLastError()};
}

struct Handle {
    HANDLE value = nullptr;
    ~Handle() { if (value && value != INVALID_HANDLE_VALUE) CloseHandle(value); }
};

struct Engine {
    HANDLE value = nullptr;
    explicit Engine(bool dynamic = false) {
        FWPM_SESSION0 session{};
        session.flags = dynamic ? FWPM_SESSION_FLAG_DYNAMIC : 0;
        session.txnWaitTimeoutInMSec = 5000;
        Check(FwpmEngineOpen0(nullptr, RPC_C_AUTHN_WINNT, nullptr, &session, &value), "Open Windows Filtering Platform");
    }
    ~Engine() { FwpmEngineClose0(value); }
};

struct Transaction {
    HANDLE engine;
    bool committed = false;
    explicit Transaction(HANDLE handle) : engine(handle) {
        Check(FwpmTransactionBegin0(engine, 0), "Begin filter transaction");
    }
    ~Transaction() { if (!committed) FwpmTransactionAbort0(engine); }
    void Commit() {
        Check(FwpmTransactionCommit0(engine), "Commit filter transaction");
        committed = true;
    }
};

GUID PersistentKey(unsigned char id) {
    GUID key = SublayerKey;
    key.Data4[7] = id;
    return key;
}

void AddFilter(HANDLE engine, const GUID& layer, const wchar_t* name, FWP_ACTION_TYPE action,
               UINT8 weight, std::initializer_list<FWPM_FILTER_CONDITION0> conditions = {},
               unsigned char persistentId = 0) {
    FWPM_FILTER0 filter{};
    filter.displayData.name = const_cast<wchar_t*>(name);
    filter.layerKey = layer;
    filter.subLayerKey = SublayerKey;
    filter.action.type = action;
    filter.weight.type = FWP_UINT8;
    filter.weight.uint8 = weight;
    filter.numFilterConditions = static_cast<UINT32>(conditions.size());
    filter.filterCondition = const_cast<FWPM_FILTER_CONDITION0*>(conditions.begin());
    if (persistentId) {
        filter.flags = FWPM_FILTER_FLAG_PERSISTENT;
        filter.filterKey = PersistentKey(persistentId);
    }
    DWORD result = FwpmFilterAdd0(engine, &filter, nullptr, nullptr);
    if (!persistentId || result != FWP_E_ALREADY_EXISTS) Check(result, "Add WFP filter");
}

FWPM_FILTER_CONDITION0 Condition(const GUID& field, FWP_DATA_TYPE type, UINT32 value,
                                FWP_MATCH_TYPE match = FWP_MATCH_EQUAL) {
    FWPM_FILTER_CONDITION0 condition{};
    condition.fieldKey = field;
    condition.matchType = match;
    condition.conditionValue.type = type;
    switch (type) {
    case FWP_UINT8: condition.conditionValue.uint8 = static_cast<UINT8>(value); break;
    case FWP_UINT16: condition.conditionValue.uint16 = static_cast<UINT16>(value); break;
    default: condition.conditionValue.uint32 = value; break;
    }
    return condition;
}

FWPM_FILTER_CONDITION0 Interface(UINT64& luid) {
    FWPM_FILTER_CONDITION0 condition{};
    condition.fieldKey = FWPM_CONDITION_IP_LOCAL_INTERFACE;
    condition.matchType = FWP_MATCH_EQUAL;
    condition.conditionValue.type = FWP_UINT64;
    condition.conditionValue.uint64 = &luid;
    return condition;
}

char GuardState(HANDLE engine) {
    unsigned active = 0;
    for (unsigned char id = 1; id <= 10; ++id) {
        const GUID key = PersistentKey(id);
        FWPM_FILTER0* filter = nullptr;
        DWORD result = FwpmFilterGetByKey0(engine, &key, &filter);
        if (result == FWP_E_FILTER_NOT_FOUND) continue;
        Check(result, "Read WFP filter");
        if (!(filter->flags & FWPM_FILTER_FLAG_DISABLED)) ++active;
        FwpmFreeMemory0(reinterpret_cast<void**>(&filter));
    }
    return active == 10 ? '1' : (active == 0 ? '0' : '?');
}

void SetGuard(bool enabled) {
    Engine engine;
    Transaction transaction(engine.value);
    if (enabled) {
        FWPM_SUBLAYER0 sublayer{};
        sublayer.subLayerKey = SublayerKey;
        sublayer.displayData.name = const_cast<wchar_t*>(L"Happ Bridge");
        sublayer.flags = FWPM_SUBLAYER_FLAG_PERSISTENT;
        sublayer.weight = 0xE000;
        DWORD result = FwpmSubLayerAdd0(engine.value, &sublayer, nullptr);
        if (result != FWP_E_ALREADY_EXISTS) Check(result, "Add WFP sublayer");

        const auto loopback = Condition(FWPM_CONDITION_FLAGS, FWP_UINT32,
                                        FWP_CONDITION_FLAG_IS_LOOPBACK, FWP_MATCH_FLAGS_ALL_SET);
        for (unsigned char index = 0; index < 4; ++index) {
            AddFilter(engine.value, Layers[index], L"Happ Bridge: block external traffic",
                      FWP_ACTION_BLOCK, 0, {}, index + 1);
            AddFilter(engine.value, Layers[index], L"Happ Bridge: local loopback",
                      FWP_ACTION_PERMIT, 15, {loopback}, index + 5);
        }

        // IPv4 DHCP discovery stays on the local link. Unicast Internet traffic remains blocked.
        const auto udp = Condition(FWPM_CONDITION_IP_PROTOCOL, FWP_UINT8, IPPROTO_UDP);
        const auto client = Condition(FWPM_CONDITION_IP_LOCAL_PORT, FWP_UINT16, 68);
        const auto server = Condition(FWPM_CONDITION_IP_REMOTE_PORT, FWP_UINT16, 67);
        const auto broadcast = Condition(FWPM_CONDITION_IP_REMOTE_ADDRESS, FWP_UINT32, INADDR_BROADCAST);
        AddFilter(engine.value, Layers[0], L"Happ Bridge: DHCP discovery",
                  FWP_ACTION_PERMIT, 15, {udp, client, server, broadcast}, 9);
        AddFilter(engine.value, Layers[2], L"Happ Bridge: DHCP reply",
                  FWP_ACTION_PERMIT, 15, {udp, client, server}, 10);
    } else {
        for (unsigned char id = 1; id <= 10; ++id) {
            const GUID key = PersistentKey(id);
            DWORD result = FwpmFilterDeleteByKey0(engine.value, &key);
            if (result != FWP_E_FILTER_NOT_FOUND) Check(result, "Remove WFP filter");
        }
        DWORD result = FwpmSubLayerDeleteByKey0(engine.value, &SublayerKey);
        if (result != FWP_E_SUBLAYER_NOT_FOUND) Check(result, "Remove WFP sublayer");
    }
    transaction.Commit();
    if (GuardState(engine.value) != (enabled ? '1' : '0')) throw Failure{"Verify WFP filters", ERROR_INVALID_STATE};
}

struct AppId {
    FWP_BYTE_BLOB* value = nullptr;
    explicit AppId(const wchar_t* path) {
        Check(FwpmGetAppIdFromFileName0(path, &value), "Identify sing-box in WFP");
    }
    ~AppId() { FwpmFreeMemory0(reinterpret_cast<void**>(&value)); }
};

void PermitTunnel(HANDLE engine, NET_LUID tunnel, const wchar_t* executable,
                  UINT32 phone, UINT16 port) {
    Transaction transaction(engine);
    const auto tunnelInterface = Interface(tunnel.Value);
    for (const auto& layer : Layers) {
        AddFilter(engine, layer, L"Happ Bridge: virtual adapter", FWP_ACTION_PERMIT, 14, {tunnelInterface});
    }

    AppId app(executable);
    FWPM_FILTER_CONDITION0 appCondition{};
    appCondition.fieldKey = FWPM_CONDITION_ALE_APP_ID;
    appCondition.matchType = FWP_MATCH_EQUAL;
    appCondition.conditionValue.type = FWP_BYTE_BLOB_TYPE;
    appCondition.conditionValue.byteBlob = app.value;
    const auto address = Condition(FWPM_CONDITION_IP_REMOTE_ADDRESS, FWP_UINT32, phone);
    const auto tcp = Condition(FWPM_CONDITION_IP_PROTOCOL, FWP_UINT8, IPPROTO_TCP);
    const auto udp = Condition(FWPM_CONDITION_IP_PROTOCOL, FWP_UINT8, IPPROTO_UDP);
    const auto socksPort = Condition(FWPM_CONDITION_IP_REMOTE_PORT, FWP_UINT16, port);
    AddFilter(engine, Layers[0], L"Happ Bridge: SOCKS5 connection", FWP_ACTION_PERMIT, 14,
              {address, tcp, socksPort});
    // SOCKS5 chooses the UDP relay port at runtime. Only the phone's IPv4 address is allowed.
    AddFilter(engine, Layers[0], L"Happ Bridge: SOCKS5 UDP relay", FWP_ACTION_PERMIT, 14,
              {appCondition, address, udp});
    transaction.Commit();
}

void StopEngine(DWORD processId, HANDLE process) {
    // sing-box removes its routes and closes Wintun on Ctrl+C. The job kills it if this fails.
    if (AttachConsole(processId)) {
        if (SetConsoleCtrlHandler(nullptr, TRUE) && GenerateConsoleCtrlEvent(CTRL_C_EVENT, 0)) {
            WaitForSingleObject(process, 4000);
        }
        FreeConsole();
    }
}

int Run(const wchar_t* executable, const wchar_t* config, const wchar_t* logPath,
        const wchar_t* wifiAlias, const wchar_t* tunnelAlias, const wchar_t* address,
        const wchar_t* portText, const wchar_t* parentText, const wchar_t* stopEvent) {
    IN_ADDR phone{};
    unsigned long port = wcstoul(portText, nullptr, 10);
    if (InetPtonW(AF_INET, address, &phone) != 1 || port == 0 || port > 65535) {
        throw Failure{"Validate SOCKS5 address", ERROR_INVALID_PARAMETER};
    }
    NET_LUID wifi{}, tunnel{};
    Check(ConvertInterfaceAliasToLuid(wifiAlias, &wifi), "Find hotspot interface");
    const UINT32 gateway = ntohl(phone.S_un.S_addr);
    const bool privateAddress = (gateway >> 24) == 10 || (gateway >> 20) == 0xAC1 ||
                                (gateway >> 16) == 0xC0A8;
    if (!privateAddress || port == 53) {
        throw Failure{"Expected private hotspot address and SOCKS port other than DNS", ERROR_INVALID_PARAMETER};
    }
    if (ConvertInterfaceAliasToLuid(tunnelAlias, &tunnel) == NO_ERROR) {
        throw Failure{"Virtual interface name is already in use", ERROR_ALREADY_EXISTS};
    }

    Handle parent{OpenProcess(SYNCHRONIZE, FALSE, wcstoul(parentText, nullptr, 10))};
    Require(parent.value != nullptr, "Open controller process");
    Handle stop{OpenEventW(SYNCHRONIZE, FALSE, stopEvent)};
    Require(stop.value != nullptr, "Open controller stop event");
    if (GuardState(Engine().value) != '1') throw Failure{"Kill switch is not active", ERROR_INVALID_STATE};

    Handle job{CreateJobObjectW(nullptr, nullptr)};
    Require(job.value != nullptr, "Create sing-box process job");
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    Require(SetInformationJobObject(job.value, JobObjectExtendedLimitInformation, &limits, sizeof(limits)),
            "Configure sing-box process job");

    SECURITY_ATTRIBUTES inheritable{sizeof(inheritable), nullptr, TRUE};
    Handle log{CreateFileW(logPath, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &inheritable,
                          CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr)};
    Require(log.value != INVALID_HANDLE_VALUE, "Open sing-box log");
    Handle input{CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &inheritable,
                            OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr)};
    Require(input.value != INVALID_HANDLE_VALUE, "Open sing-box input");
    STARTUPINFOW startup{};
    startup.cb = sizeof(startup);
    startup.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
    startup.wShowWindow = SW_HIDE;
    startup.hStdInput = input.value;
    startup.hStdOutput = log.value;
    startup.hStdError = log.value;
    PROCESS_INFORMATION processInfo{};
    std::wstring command = L"\"" + std::wstring(executable) + L"\" run --disable-color -c \"" + config + L"\"";
    Require(CreateProcessW(executable, command.data(), nullptr, nullptr, TRUE,
                          CREATE_SUSPENDED | CREATE_NEW_CONSOLE, nullptr, nullptr, &startup, &processInfo),
            "Start sing-box");
    Handle process{processInfo.hProcess}, thread{processInfo.hThread};
    if (!AssignProcessToJobObject(job.value, process.value)) {
        DWORD error = GetLastError();
        TerminateProcess(process.value, 1);
        throw Failure{"Contain sing-box process", error};
    }
    Require(ResumeThread(thread.value) != static_cast<DWORD>(-1), "Resume sing-box");

    const HANDLE watched[] = {parent.value, stop.value, process.value};
    for (unsigned attempt = 0; attempt < 100; ++attempt) {
        DWORD wait = WaitForMultipleObjects(3, watched, FALSE, 100);
        if (wait == WAIT_OBJECT_0 || wait == WAIT_OBJECT_0 + 1) {
            StopEngine(processInfo.dwProcessId, process.value);
            return 0;
        }
        if (wait == WAIT_OBJECT_0 + 2) throw Failure{"sing-box exited while starting", ERROR_PROCESS_ABORTED};
        Require(wait == WAIT_TIMEOUT, "Wait for virtual adapter");
        if (ConvertInterfaceAliasToLuid(tunnelAlias, &tunnel) == NO_ERROR) {
            {
                Engine session(true);
                PermitTunnel(session.value, tunnel, executable, gateway, static_cast<UINT16>(port));
                std::puts("READY");
                std::fflush(stdout);
                wait = WaitForMultipleObjects(3, watched, FALSE, INFINITE);
            }
            if (wait == WAIT_OBJECT_0 || wait == WAIT_OBJECT_0 + 1) {
                StopEngine(processInfo.dwProcessId, process.value);
                return 0;
            }
            if (wait == WAIT_OBJECT_0 + 2) throw Failure{"sing-box stopped", ERROR_PROCESS_ABORTED};
            Require(FALSE, "Monitor sing-box");
        }
    }
    throw Failure{"Virtual adapter did not appear", ERROR_TIMEOUT};
}

int ProbeUdp() {
    WSADATA winsock{};
    Check(WSAStartup(MAKEWORD(2, 2), &winsock), "Initialize UDP probe");
    addrinfo hints{};
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_DGRAM;
    addrinfo* results = nullptr;
    if (getaddrinfo("stun.cloudflare.com", "3478", &hints, &results) != 0) return 1;

    // STUN Binding Request with the required magic cookie and a fresh transaction ID.
    unsigned char request[20] = {0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42};
    bool success = false;
    if (BCryptGenRandom(nullptr, request + 8, 12, BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0) {
        SOCKET socketHandle = socket(results->ai_family, results->ai_socktype, results->ai_protocol);
        if (socketHandle != INVALID_SOCKET) {
            DWORD receiveTimeout = 3000;
            setsockopt(socketHandle, SOL_SOCKET, SO_RCVTIMEO,
                       reinterpret_cast<const char*>(&receiveTimeout), sizeof(receiveTimeout));
            if (connect(socketHandle, results->ai_addr, static_cast<int>(results->ai_addrlen)) == 0 &&
                send(socketHandle, reinterpret_cast<const char*>(request), sizeof(request), 0) == sizeof(request)) {
                unsigned char response[1500]{};
                int length = recv(socketHandle, reinterpret_cast<char*>(response), sizeof(response), 0);
                success = length >= 20 && response[0] == 1 && response[1] == 1 &&
                          std::memcmp(request + 4, response + 4, 16) == 0;
            }
            closesocket(socketHandle);
        }
    }
    freeaddrinfo(results);
    WSACleanup();
    return success ? 0 : 1;
}
} // namespace

int wmain(int argc, wchar_t** argv) {
    try {
        if (argc == 2 && wcscmp(argv[1], L"on") == 0) SetGuard(true);
        else if (argc == 2 && wcscmp(argv[1], L"off") == 0) SetGuard(false);
        else if (argc == 2 && wcscmp(argv[1], L"status") == 0) std::printf("%c\n", GuardState(Engine().value));
        else if (argc == 2 && wcscmp(argv[1], L"probe-udp") == 0) return ProbeUdp();
        else if (argc == 11 && wcscmp(argv[1], L"run") == 0) return Run(argv[2], argv[3], argv[4], argv[5], argv[6], argv[7], argv[8], argv[9], argv[10]);
        else return 2;
        return 0;
    } catch (const Failure& failure) {
        std::fprintf(stderr, "%s (0x%08lX)\n", failure.operation, failure.code);
        return 1;
    }
}
