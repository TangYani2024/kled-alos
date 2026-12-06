/*
 * 安全空桩：替代 /vendor/bin/crossystem，绝不读写 SPI Flash / NVRAM / EC。
 * 作用：Googlebook 的 boot-control HAL 每次开机成功后会调用
 *   crossystem fw_result=success ...
 * 若返回非零则触发 checkpoint 失败并强制重启。
 * 此空桩对所有写属性调用（参数含 '='）静默返回 0，对只读查询返回 1。
 */
#include <string.h>

int main(int argc, char **argv) {
    if (argc < 2) {
        return 1;
    }
    for (int i = 1; i < argc; i++) {
        if (strchr(argv[i], '=') != NULL) {
            return 0;
        }
    }
    return 1;
}
