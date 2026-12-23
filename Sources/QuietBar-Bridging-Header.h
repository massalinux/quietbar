#ifndef QuietBar_Bridging_Header_h
#define QuietBar_Bridging_Header_h

#include <stdbool.h>
#include <stdint.h>

bool qb_sandbox_can_read(const char *path);
bool qb_sandbox_can_write(const char *path);
int32_t qb_terminate_user_daemon(const char *process_name, bool force_kill);

#endif /* QuietBar_Bridging_Header_h */
