// System keychain helper for MarvellW8897 WPA2 credentials (root-only).
#include <Security/Security.h>
#include <readpassphrase.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int read_passphrase_from_stdin(char *buf, size_t cap)
{
    if (!fgets(buf, (int)cap, stdin)) return 0;
    size_t n = strlen(buf);
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) {
        buf[--n] = '\0';
    }
    return n >= 8 && n <= 63;
}

int main(int argc, char **argv)
{
    if (argc != 3 || geteuid() != 0) return 2;
    const int store = strcmp(argv[1], "store") == 0;
    const int store_stdin = strcmp(argv[1], "store-stdin") == 0;
    const int check = strcmp(argv[1], "check") == 0;
    const int stream = strcmp(argv[1], "read") == 0;
    const int del = strcmp(argv[1], "delete") == 0;
    if ((!store && !store_stdin && !check && !stream && !del) ||
        (stream && isatty(STDOUT_FILENO))) {
        return 2;
    }

    const char service[] = "org.marvellw8897.wpa2";
    const char *ssid = argv[2];
    const size_t ssid_len = strlen(ssid);
    if (ssid_len == 0 || ssid_len > 32) return 2;

    SecKeychainRef keychain = NULL;
    SecKeychainItemRef item = NULL;
    UInt32 length = 0;
    void *bytes = NULL;
    OSStatus status = SecKeychainSetUserInteractionAllowed(store ? true : false);
    if (status == errSecSuccess)
        status = SecKeychainOpen("/Library/Keychains/System.keychain", &keychain);
    if (status != errSecSuccess) goto done;

    status = SecKeychainFindGenericPassword(
        keychain, sizeof(service) - 1, service,
        (UInt32)ssid_len, ssid,
        (store || store_stdin || del) ? NULL : &length,
        (store || store_stdin || del) ? NULL : &bytes,
        &item);

    if (del) {
        if (status == errSecItemNotFound) {
            status = errSecSuccess;
        } else if (status == errSecSuccess && item) {
            status = SecKeychainItemDelete(item);
        }
    } else if ((store || store_stdin) &&
               (status == errSecSuccess || status == errSecItemNotFound)) {
        char password[1024] = {0};
        int ok = 0;
        if (store) {
            ok = readpassphrase("请输入 Wi-Fi 密码（输入时隐藏）: ",
                                password, sizeof(password), RPP_REQUIRE_TTY) != NULL &&
                 strlen(password) >= 8 && strlen(password) <= 63;
        } else {
            ok = read_passphrase_from_stdin(password, sizeof(password));
        }
        if (!ok) {
            fprintf(stderr, "WPA2 密码需要 8 至 63 字节。\n");
            status = errSecParam;
        } else if (item) {
            status = SecKeychainItemModifyAttributesAndData(
                item, NULL, (UInt32)strlen(password), password);
        } else {
            status = SecKeychainAddGenericPassword(
                keychain, sizeof(service) - 1, service,
                (UInt32)ssid_len, ssid, (UInt32)strlen(password), password, NULL);
        }
        memset_s(password, sizeof(password), 0, sizeof(password));
    } else if (!store && !store_stdin && !del && status == errSecSuccess) {
        if (length < 8 || length > 63 || memchr(bytes, '\n', length) || memchr(bytes, 0, length)) {
            status = errSecDecode;
        } else if (stream && (fwrite(bytes, 1, length, stdout) != length ||
                              putchar('\n') == EOF || fflush(stdout) != 0)) {
            status = errSecIO;
        }
    }

done:
    if (bytes) SecKeychainItemFreeContent(NULL, bytes);
    if (item) CFRelease(item);
    if (keychain) CFRelease(keychain);
    if (status != errSecSuccess && !check)
        fprintf(stderr, "System keychain error %d\n", (int)status);
    return status == errSecSuccess ? 0 : 1;
}
