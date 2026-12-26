// SPDX-License-Identifier: GPL-3.0-only
// Keep NLM/WinDNS details out of the LAN protocol. Registration is optional.
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <iphlpapi.h>
#include <netlistmgr.h>
#include <windns.h>
#include <wrl/client.h>
#include <atomic>
#include <cwchar>
#include <memory>
#include <new>

using Microsoft::WRL::ComPtr;

namespace {
struct Apartment {
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~Apartment() { if (SUCCEEDED(hr)) CoUninitialize(); }
};

// One process-lifetime system DLL reference, including during late callbacks.
// Don't add an import that could prevent the host from starting on older Windows.
struct Dns {
    HMODULE dll = LoadLibraryExW(L"dnsapi.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    template<class T> T load(const char* name) {
        return dll ? reinterpret_cast<T>(GetProcAddress(dll, name)) : nullptr;
    }
    decltype(&DnsServiceConstructInstance) create = load<decltype(create)>("DnsServiceConstructInstance");
    decltype(&DnsServiceFreeInstance) free = load<decltype(free)>("DnsServiceFreeInstance");
    decltype(&DnsServiceRegister) publish = load<decltype(publish)>("DnsServiceRegister");
    decltype(&DnsServiceRegisterCancel) cancel = load<decltype(cancel)>("DnsServiceRegisterCancel");
    decltype(&DnsServiceDeRegister) withdraw = load<decltype(withdraw)>("DnsServiceDeRegister");
    bool available() const { return create && free && publish && cancel && withdraw; }
};
const Dns& dns() {
    static const Dns api;
    return api;
}

enum class Phase { Pending, Published, Failed, Stopped, Withdrawing };
struct Record {
    // The Rust owner holds one reference. Each pending native operation holds
    // another, even after cancellation. Never wait for a callback on shutdown.
    std::atomic<unsigned> refs{1};
    std::atomic<Phase> phase{Phase::Pending};
    DNS_SERVICE_REGISTER_REQUEST request{};
    DNS_SERVICE_CANCEL cancellation{};

    ~Record() {
        if (request.pServiceInstance) dns().free(request.pServiceInstance);
    }
    void release() { if (--refs == 0) delete this; }

    void withdraw() {
        phase = Phase::Withdrawing;
        ++refs;
        if (dns().withdraw(&request, nullptr) != DNS_REQUEST_PENDING) release();
    }

    static void WINAPI complete(DWORD status, void* context, DNS_SERVICE_INSTANCE* result) {
        auto* self = static_cast<Record*>(context);
        // The callback owns a separate copy, including on deregistration.
        if (result && result != self->request.pServiceInstance) dns().free(result);
        Phase expected = Phase::Pending;
        if (!self->phase.compare_exchange_strong(expected, status == ERROR_SUCCESS
                ? Phase::Published : Phase::Failed) &&
            expected == Phase::Stopped && status == ERROR_SUCCESS) {
            // Registration won a race with Cancel. It now needs a real goodbye.
            self->withdraw();
        }
        self->release();
    }
};
}

// Like lan-profile.ps1, restrict publication to active physical LAN adapters.
// Return all categories, so Rust can reject ambiguous profiles on the same NIC.
// The visitor is synchronous. Any failed enumeration invalidates the snapshot.
extern "C" bool flashlink_lan_profiles(void* context,
    void (*visit)(void*, ULONG, const GUID*, ULONG, bool)) noexcept {
    if (!dns().available()) return false;
    Apartment apartment;
    if (FAILED(apartment.hr)) return false;
    ComPtr<INetworkListManager> manager;
    if (FAILED(CoCreateInstance(__uuidof(NetworkListManager), nullptr, CLSCTX_ALL,
                               IID_PPV_ARGS(manager.GetAddressOf())))) return false;
    ComPtr<IEnumNetworkConnections> connections;
    if (FAILED(manager->GetNetworkConnections(connections.GetAddressOf()))) return false;
    PMIB_UNICASTIPADDRESS_TABLE table = nullptr;
    if (GetUnicastIpAddressTable(AF_INET, &table) != NO_ERROR) return false;
    std::unique_ptr<MIB_UNICASTIPADDRESS_TABLE, decltype(&FreeMibTable)> cleanup(table, &FreeMibTable);
    for (;;) {
        ComPtr<INetworkConnection> connection;
        ULONG count = 0;
        HRESULT hr = connections->Next(1, connection.GetAddressOf(), &count);
        if (hr == S_FALSE) return true;
        if (hr != S_OK || count != 1 || !connection) return false;
        VARIANT_BOOL connected = VARIANT_FALSE;
        if (FAILED(connection->get_IsConnected(&connected))) return false;
        if (!connected) continue;
        GUID adapter{};
        MIB_IF_ROW2 nic{};
        if (FAILED(connection->GetAdapterId(&adapter)) ||
            ConvertInterfaceGuidToLuid(&adapter, &nic.InterfaceLuid) != NO_ERROR ||
            GetIfEntry2(&nic) != NO_ERROR) return false;
        if (!nic.InterfaceAndOperStatusFlags.HardwareInterface || nic.OperStatus != IfOperStatusUp ||
            (nic.Type != IF_TYPE_ETHERNET_CSMACD && nic.Type != IF_TYPE_IEEE80211)) continue;
        ComPtr<INetwork> network;
        GUID networkId{};
        NLM_NETWORK_CATEGORY category{};
        if (FAILED(connection->GetNetwork(network.GetAddressOf())) || !network ||
            FAILED(network->GetNetworkId(&networkId)) ||
            FAILED(network->GetCategory(&category))) return false;
        for (ULONG i = 0; i < table->NumEntries; ++i) {
            const auto& row = table->Table[i];
            if (row.InterfaceLuid.Value != nic.InterfaceLuid.Value ||
                row.InterfaceIndex != nic.InterfaceIndex || row.SkipAsSource ||
                row.DadState != IpDadStatePreferred || row.Address.si_family != AF_INET) continue;
            visit(context, nic.InterfaceIndex, &networkId, row.Address.Ipv4.sin_addr.s_addr,
                  category == NLM_NETWORK_CATEGORY_PRIVATE);
        }
    }
}

extern "C" Record* flashlink_bonjour_start(ULONG index, ULONG address, WORD port,
                                           unsigned long long nonce) noexcept {
    if (!index || !dns().available()) return nullptr;
    // No computer name, persistent identifier, pairing material or TXT data.
    wchar_t service[96], host[48];
    std::swprintf(service, 96, L"FL-%016llx._flashlink._udp.local", nonce);
    std::swprintf(host, 48, L"fl-%016llx.local", nonce);
    auto* record = new (std::nothrow) Record;
    if (!record) return nullptr;
    auto& request = record->request;
    request.pServiceInstance = dns().create(service, host, &address, nullptr, port, 0, 0, 0, nullptr, nullptr);
    if (!request.pServiceInstance) {
        delete record;
        return nullptr;
    }
    request.Version = DNS_QUERY_REQUEST_VERSION1;
    request.InterfaceIndex = index; // never advertise on all interfaces
    request.pServiceInstance->dwInterfaceIndex = index;
    request.pQueryContext = record;
    request.pRegisterCompletionCallback = Record::complete;
    request.unicastEnabled = FALSE;
    ++record->refs;
    if (dns().publish(&request, &record->cancellation) != DNS_REQUEST_PENDING) {
        // A synchronous error schedules no callback.
        delete record;
        return nullptr;
    }
    return record;
}

extern "C" bool flashlink_bonjour_failed(const Record* record) noexcept {
    return record->phase == Phase::Failed;
}

extern "C" void flashlink_bonjour_stop(Record* record) noexcept {
    switch (record->phase.exchange(Phase::Stopped)) {
        case Phase::Pending: dns().cancel(&record->cancellation); break;
        case Phase::Published: record->withdraw(); break;
        default: break;
    }
    record->release();
}
