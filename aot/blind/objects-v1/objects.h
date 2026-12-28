#include <stdint.h>
struct Node { uint32_t left,right,link,mark; uint64_t field,key; };
uint64_t objects(uint32_t mode, uint32_t count, struct Node *nodes, const uint32_t *requests, uint32_t *out);
