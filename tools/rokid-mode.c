// Read or set the Rokid glasses' display mode (0 = 2D, 1 = 3D side by side,
// others vendor specific) with the vendor control requests Monado's driver
// uses: 0x81 reads it back, 0x01 sets it (wValue = mode, wIndex = 1).
// Plain IOKit, so it needs no libusb and runs on any macOS the app supports.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <stdio.h>
#include <stdlib.h>

static IOUSBDeviceInterface **open_glasses(void) {
	CFMutableDictionaryRef match = IOServiceMatching(kIOUSBDeviceClassName);
	int vid = 0x04d2, pid = 0x2002;
	CFDictionarySetValue(match, CFSTR(kUSBVendorID), CFNumberCreate(NULL, kCFNumberIntType, &vid));
	CFDictionarySetValue(match, CFSTR(kUSBProductID), CFNumberCreate(NULL, kCFNumberIntType, &pid));
	io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, match);
	if (!svc) return NULL;
	IOCFPlugInInterface **plug = NULL;
	SInt32 score;
	kern_return_t kr = IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID,
	                                                     kIOCFPlugInInterfaceID, &plug, &score);
	IOObjectRelease(svc);
	if (kr || !plug) return NULL;
	IOUSBDeviceInterface **dev = NULL;
	(*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&dev);
	(*plug)->Release(plug);
	return dev;
}

int main(int argc, char **argv) {
	IOUSBDeviceInterface **dev = open_glasses();
	if (!dev) { fprintf(stderr, "glasses not found\n"); return 1; }
	// Device requests on endpoint 0 need no exclusive open
	unsigned char data[64] = {0};
	IOUSBDevRequest get = {
		.bmRequestType = USBmakebmRequestType(kUSBIn, kUSBVendor, kUSBDevice),
		.bRequest = 0x81, .wValue = 0, .wIndex = 1, .wLength = sizeof data, .pData = data,
	};
	IOReturn r = (*dev)->DeviceRequest(dev, &get);
	if (r) printf("get mode: 0x%x\n", r);
	else printf("mode %d\n", data[1]);
	int status = 0;
	if (argc > 1) {
		unsigned char one[1] = {1};
		IOUSBDevRequest set = {
			.bmRequestType = USBmakebmRequestType(kUSBOut, kUSBVendor, kUSBDevice),
			.bRequest = 0x01, .wValue = (UInt16)atoi(argv[1]), .wIndex = 1, .wLength = 1, .pData = one,
		};
		r = (*dev)->DeviceRequest(dev, &set);
		printf("set mode %s: %s\n", argv[1], r ? "failed" : "ok");
		status = r ? 1 : 0;
	}
	(*dev)->Release(dev);
	return status;
}
