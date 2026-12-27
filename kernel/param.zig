pub const n_proc = 64; // maximum number of processes
pub const n_cpu = 8; // maximum number of CPUs
pub const n_ofile = 24; // open files per process
pub const n_file = 160; // open files per system
pub const n_inode = 128; // maximum number of active i-nodes
pub const n_dev = 10; // maximum major device number
pub const root_dev = 1; // device number of file system root disk
pub const max_arg = 32; // max exec arguments
pub const max_opblocks = 10; // max # of blocks a normal FS op writes (write chunking)
/// On-disk journal blocks (header + 127 log slots).  Large enough for a single
/// unlink/truncate to free blocks across every bitmap block of the 768 MiB
/// persistent SD filesystem in one atomic transaction.
pub const log_size = 128;
/// Disk block cache.  Must be larger than the maximum number of blocks a
/// transaction can pin (at most log_size - 1 home blocks + working buffers).
pub const n_buf = 160;
pub const fs_size = 4096; // size of file system in blocks
pub const max_path = 128; // maximum file path name
pub const user_stack = 3; // user stack pages
