//go:build windows

package alert

import "os"

// inheritStateOwner is a no-op on Windows, where the service/user split this
// protects does not exist.
func inheritStateOwner(*os.File, string) {}
