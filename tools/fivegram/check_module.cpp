#include <rime_api.h>

int main() {
  auto api = rime_get_api();
  return api && api->find_module("tiger_native") ? 0 : 1;
}
