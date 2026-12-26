/// Where the lock is in its cycle.
enum AccessState {
  locked,
  authenticating,
  open,
  failed,
  lockout,
  quickLocked,
}

