import Darwin

/// What this process's memory is made of, as `vmmap --summary` shows it from outside.
nonisolated enum KeyboardMemoryRegions {
    struct KernelError: Error {
        let code: kern_return_t
    }

    /// The tag private pages of mapped files are reported under, mostly the writable data of
    /// the app's and iOS's own code, which the kernel leaves untagged.
    static let fileTag = -1

    /// Dirty and swapped-out bytes by the tag whoever mapped them gave (`VM_MEMORY_…` in
    /// `mach/vm_statistics.h`). Memory that isn't mapped here, as some of the graphics memory
    /// iOS counts, isn't in it.
    static func bytesByTag() throws(KernelError) -> [Int: Int] {
        var bytes: [Int: Int] = [:]
        var address: vm_address_t = 0
        var depth: natural_t = 0
        while true {
            var size: vm_size_t = 0
            var info = vm_region_submap_info_64()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    vm_region_recurse_64(mach_task_self_, &address, &size, &depth, $0, &count)
                }
            }
            // Past the last region.
            if result == KERN_INVALID_ADDRESS { return bytes }
            guard result == KERN_SUCCESS else { throw KernelError(code: result) }
            if info.is_submap != 0 {
                depth += 1
                continue
            }
            let pages = Int(info.pages_dirtied) - Int(info.pages_reusable) + Int(info.pages_swapped_out)
            if pages > 0 {
                let tag = info.user_tag == 0 && info.external_pager != 0 ? fileTag : Int(info.user_tag)
                bytes[tag, default: 0] += pages * Int(getpagesize())
            }
            let (next, wraps) = address.addingReportingOverflow(size)
            if wraps { return bytes }
            address = next
        }
    }
}
