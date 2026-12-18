"""Exercise real Swift and firmware channel code with fake GATT, time and HID."""
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess
tests = Path(__file__).resolve().parent
base = tests.parent / "joyride-hands"
mbed = Path(os.environ["MBEDTLS_INCLUDE"]).resolve()
library = Path(os.environ["MBEDCRYPTO_LIB"]).resolve()
src=(base/'joyride-hands.ino').read_text()
swift=(tests.parents[1]/'Joyride/Hands/HandsBridge.swift').read_text()
def section(a,b):
    return src[src.index(a):src.index(b,src.index(a))]
def exercise():
    # The device dependencies below are simulated. Compile the actual enrollment
    # policy to verify that only USB setup expires.
    for name in ('nvs.h', 'esp_random.h'):
        Path(name).touch()
    Path('flow.swift').write_text('import Foundation\nimport CryptoKit\n'+swift[swift.index('struct BoardChannel'):swift.index('private enum BoardEnrollment')]+'''
var link = BoardChannel(secret: Data(0..<32), phone: Data(32..<48), board: Data(48..<64))
let frames = [Data([1]),Data([6,0]),Data([2]),Data([6,1]),Data([3]),Data([2]),Data([4])]
for (i,data) in frames.enumerated() {
    let key = link.seal(data)!
    print("static const Bytes packet" + String(i) + " = {" + key.map{String($0)}.joined(separator:",") + "};")
}
''')
    vectors=subprocess.check_output(['swift','flow.swift'],text=True)
    Path('flow.cpp').write_text('''
#include <cstdio>
#include <cassert>
#include <mutex>
#include <atomic>
#include <vector>
#include <functional>
#include "secure_link.h"
#include "keyboard.h"
using Bytes=std::vector<uint8_t>;
constexpr uint16_t BLE_HS_CONN_HANDLE_NONE=65535;
uint32_t now=400;
uint32_t millis(){return now;}
std::function<void()> next;
void delay(int dt){now+=dt;if(next){auto cb=next;next=nullptr;cb();}}
int presses=0,lifts=0;
struct NimBLECharacteristic {
    Bytes bytes;
    Bytes getValue() { return bytes; }
    bool notify(const uint8_t *data, size_t n, uint16_t host) {
        assert(host==1);
        if(n==8) { if(data[2]) ++presses; else ++lifts; }
        bytes=Bytes(data,data+n);return true;
    }
} sender, keyboard, response;
auto *stateChar=&response;
auto *inputKeyboard=&keyboard;
std::atomic<uint16_t> keyboardHost{1};
struct NimBLEConnInfo {
    uint16_t handle=1;
    uint16_t getConnHandle(){return handle;}
    bool encrypted=true, bonded=true;
    bool isEncrypted() const { return encrypted; }
    bool isBonded() const { return bonded; }
    struct Address {
        uint8_t bytes[6];
        uint8_t getType() const { return 1; }
        const uint8_t* getVal() const { return bytes; }
    } identity{{1}};
    Address getIdAddress() const { return identity; }
};

// No USB input. The clock advances only when the firmware waits.
int64_t esp_timer_get_time(){return int64_t(now)*1000;}
struct {
    void println(const char*){}
    int available(){return 0;}
    size_t readBytes(uint8_t*,size_t){return 0;}
} Serial;
using nvs_handle_t=int;
using esp_err_t=int;
constexpr int ESP_OK=0, ESP_ERR_NVS_NOT_FOUND=1, NVS_READWRITE=2;
int nvs_open(const char*,int,int*){return ESP_OK;}
int nvs_get_blob(int,const char*,void*,size_t*){return ESP_ERR_NVS_NOT_FOUND;}
int nvs_set_blob(int,const char*,const void*,size_t){return ESP_OK;}
int nvs_commit(int){return ESP_OK;}
#include "enrollment.h"
void esp_fill_random(uint8_t *buf,int n){for(int i=0;i<n;i++)buf[i]=48+i;}
namespace Face {void setMode(const char*,uint16_t){}}
struct NimBLECharacteristicCallbacks {
    virtual void onWrite(NimBLECharacteristic*,NimBLEConnInfo&) =0;
};
using QueueHandle_t=int;
uint32_t queuedStamp=0;
int writes=0;
template<class C> int xQueueSend(int,const C *cmd,int){++writes;queuedStamp=cmd->epoch;return 1;}
'''+vectors+section('static std::mutex linkLock;', 'static bool physicalRequest')+section('static bool typeAscii','// One allowlisted')+section('struct Command {','static bool inRange')+'''
int main(){
    auto start=millis();
    assert(!Enrollment::setup() && millis()-start==180000);
    // Provision a test key and wait a full day before the first handshake.
    for(int i=0;i<32;++i) Enrollment::key[i]=i;
    now+=86400000;
    NimBLEConnInfo info;
    CmdCallbacks commandsIn;
    NimBLECharacteristicCallbacks& cb=commandsIn;
    auto write=[&](const Bytes& data){sender.bytes=data;cb.onWrite(&sender,info);};
    client=1;
    Bytes hello={0x4a};for(int i=32;i<48;++i) hello.push_back(i);
    write(hello);assert(response.bytes.size()==41);
    info.handle=2;write(packet0);assert(!authorized);
    info.handle=1;info.encrypted=false;write(packet0);assert(!authorized);
    info.encrypted=true;info.bonded=false;write(packet0);assert(!authorized);
    info.bonded=true;
    auto damaged=packet0;damaged.back()^=1;write(damaged);
    assert(!authorized && !Enrollment::pinned);
    write(packet0);assert(authorized && Enrollment::pinned);
    info.identity.bytes[0]=2;write(packet2);assert(!armed);
    info.identity.bytes[0]=1;
    puts("PASS 3-minute USB timeout, first Bluetooth verification after 24h, bond, key proof, owner pin");
    write(packet1);assert(!writes);
    write(packet2);write(packet3);write(packet3);assert(writes==1);
    executing=queuedStamp;
    next=[&]{write(packet4);};
    assert(!typeAscii("sample",6,1));assert(presses==1 && lifts==1);
    assert(!permitted(1));write(packet5);assert(!permitted(1));executing=generation;
    assert(permitted(1));now+=2501;assert(!permitted(1));write(packet6);assert(!permitted(1));
    puts("PASS valid app/board exchange, wrong peer, unencrypted, idle, replay, interruption after one key with release, expired heartbeat, obsolete queue");
}
''')

    for name, source in [('vectors', tests/'secure_link_test.cpp'), ('flow', Path('flow.cpp'))]:
        subprocess.run(['clang++','-std=c++17','-fsanitize=address,undefined','-I','.', '-I',str(base),'-I',str(mbed),
                        str(source),str(library),'-o',name],check=True)
        subprocess.run(['./'+name],check=True)


if __name__ == '__main__':
    with TemporaryDirectory() as directory:
        os.chdir(directory)
        exercise()
