// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A per-machine binary archive of path tracing's ray and composition pipelines (mcopt.shade.ptgi.test.archive).
// GiWarmUp opens it in the background. Until it is published every function here is the plain call it wraps.
//
// Open, each pipeline the tracer and the warm-up build names the archive in its descriptor (binaryArchives), so Metal takes
// its GPU code from the file when it is there, and afterwards adds it (addCompute/RenderPipelineFunctionsWithDescriptor);
// GiWarmUp writes the file back once it grew. Apple's documentation: an archive that does not match the GPU or the OS build
// is not an error, Metal compiles as without it, and an OS update may invalidate its binaries (they are then compiled again
// from the Metal IR it keeps). The file's name carries the shader source's hash, the GPU's name and the OS build, so a mod
// or macOS update starts a new file rather than reading a stale one. tools/shade/giwarm measures whether it helps.
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>

enum { GI_ARCHIVE_MAX_BYTES = 192 * 1024 * 1024 };
static os_unfair_lock giArchiveLock = OS_UNFAIR_LOCK_INIT;
static _Atomic int giArchiveAdded; // pipelines added since the last save
static bool giArchiveSuspended; // oversized output: stop growing or serializing this session's archive

static void giArchiveAddCompute(MTLComputePipelineDescriptor *desc) {
	id<MTLBinaryArchive> archive = atomic_load_explicit(&giArchive, memory_order_acquire);
	os_unfair_lock_lock(&giArchiveLock);
	if (!giArchiveSuspended && [archive addComputePipelineFunctionsWithDescriptor:desc error:NULL]) atomic_fetch_add(&giArchiveAdded, 1);
	os_unfair_lock_unlock(&giArchiveLock);
}
// (Metal's add returns success for a pipeline the archive already holds: a second launch with a complete archive counted
// every pipeline it built as added, 104 at quality in tools/shade/giwarm, and wrote the file again. So each is looked up in
// the archive first, MTLPipelineOptionFailOnBinaryArchiveMiss, and compiled and added only when that misses; giRayCreate
// likewise.)
static id<MTLRenderPipelineState> giArchiveRender(id<MTLDevice> device, MTLRenderPipelineDescriptor *pd, NSError **error) {
	id<MTLBinaryArchive> archive = atomic_load_explicit(&giArchive, memory_order_acquire);
	if (archive) pd.binaryArchives = @[archive];
	id<MTLRenderPipelineState> pipeline = archive ? [device newRenderPipelineStateWithDescriptor:pd options:MTLPipelineOptionFailOnBinaryArchiveMiss
	                                                                                 reflection:nil error:NULL] : nil;
	if (pipeline) return pipeline;
	pipeline = [device newRenderPipelineStateWithDescriptor:pd error:error];
	if (archive && pipeline) {
		os_unfair_lock_lock(&giArchiveLock);
		if (!giArchiveSuspended && [archive addRenderPipelineFunctionsWithDescriptor:pd error:NULL]) atomic_fetch_add(&giArchiveAdded, 1);
		os_unfair_lock_unlock(&giArchiveLock);
	}
	return pipeline;
}

static NSString *giArchivePath(id<MTLDevice> device, NSString *dir, const char *sourceHash) {
	NSString *os = NSProcessInfo.processInfo.operatingSystemVersionString; // "Version 27.2 (Build 26B123)"
	NSMutableString *key = [NSMutableString stringWithFormat:@"ptgi-%s-%@-%@", sourceHash, device.name, os];
	NSCharacterSet *keep = [NSCharacterSet alphanumericCharacterSet];
	for (NSUInteger i = 0; i < key.length; i++)
		if (![keep characterIsMember:[key characterAtIndex:i]] && [key characterAtIndex:i] != '-')
			[key replaceCharactersInRange:NSMakeRange(i, 1) withString:@"_"];
	return [dir stringByAppendingPathComponent:[key stringByAppendingString:@".binarchive"]];
}
static NSString *giArchiveFile;

// Opens (or starts) this machine's archive in dir for a shader source with this hash. 1 if one was read from disk, 2 if a
// new empty one was started (none there, or it could not be read), 0 if none is open. One archive worker per process.
int mc_gipixel_archive_open(const char *dir, const char *sourceHash) {
	@autoreleasepool {
		if (!dir || !*dir || !sourceHash || !*sourceHash) return 0;
		NSString *directory = [NSString stringWithUTF8String:dir];
		if (!directory.length || ![NSString stringWithUTF8String:sourceHash]) return 0;
		if (atomic_load_explicit(&giArchive, memory_order_acquire)) return 1;
		id<MTLDevice> device = [MTLCreateSystemDefaultDevice() autorelease];
		if (!device) return 0;
		NSString *path = giArchivePath(device, directory, sourceHash);
		if (![[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL]) return 0;
		struct stat st;
		bool exists = lstat(path.fileSystemRepresentation, &st) == 0;
		if (exists ? !S_ISREG(st.st_mode) : errno != ENOENT) return 0;
		// Archives for another shader source, GPU or OS build are never read again: deleted, so they do not pile up.
		for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:NULL])
			if ([name hasPrefix:@"ptgi-"] && ([name hasSuffix:@".binarchive"] || [name hasSuffix:@".binarchive.tmp"]) && ![name isEqualToString:path.lastPathComponent])
				unlink([directory stringByAppendingPathComponent:name].fileSystemRepresentation);
		MTLBinaryArchiveDescriptor *d = [[MTLBinaryArchiveDescriptor new] autorelease];
		int result = 2;
		id<MTLBinaryArchive> archive = nil;
		if (exists && st.st_size > 0 && st.st_size <= GI_ARCHIVE_MAX_BYTES) {
			d.url = [NSURL fileURLWithPath:path];
			NSError *error = nil;
			archive = [device newBinaryArchiveWithDescriptor:d error:&error];
			if (archive) result = 1;
			else fprintf(stderr, "[mcopt] GI binary archive unreadable, starting a new one: %s\n", error.localizedDescription.UTF8String ?: "?");
		}
		if (!archive) {
			d.url = nil;
			archive = [device newBinaryArchiveWithDescriptor:d error:NULL];
		}
		if (!archive) return 0;
		giArchiveFile = [path retain];
		atomic_store_explicit(&giArchive, archive, memory_order_release); // retained for the process's lifetime
		return result;
	}
}

// Writes the archive back if pipelines were added since it was read or last written: to a temporary file, then renamed
// over the old one. The number of pipelines it added, 0 if there was nothing to write, -1 on failure. Any thread.
int mc_gipixel_archive_save(void) {
	@autoreleasepool {
		id<MTLBinaryArchive> archive = atomic_load_explicit(&giArchive, memory_order_acquire);
		if (!archive) return 0;
		os_unfair_lock_lock(&giArchiveLock);
		int added = atomic_load(&giArchiveAdded);
		if (!added || giArchiveSuspended) {
			os_unfair_lock_unlock(&giArchiveLock);
			return 0;
		}
		NSString *temporary = [giArchiveFile stringByAppendingString:@".tmp"];
		const char *tmp = temporary.fileSystemRepresentation;
		NSError *error = nil;
		struct stat st;
		bool written = (unlink(tmp) == 0 || errno == ENOENT) && [archive serializeToURL:[NSURL fileURLWithPath:temporary] error:&error];
		bool regular = lstat(tmp, &st) == 0 && S_ISREG(st.st_mode);
		if (regular && st.st_size > GI_ARCHIVE_MAX_BYTES) giArchiveSuspended = true;
		bool ok = written && regular && st.st_size > 0 && !giArchiveSuspended && rename(tmp, giArchiveFile.fileSystemRepresentation) == 0;
		if (ok) {
			atomic_store(&giArchiveAdded, 0);
		} else {
			unlink(tmp);
			fprintf(stderr, "[mcopt] GI binary archive not written: %s\n", giArchiveSuspended ? "over 192 MiB; writes suspended" :
			        (error.localizedDescription.UTF8String ?: "temporary file check or rename failed"));
		}
		os_unfair_lock_unlock(&giArchiveLock);
		return ok ? added : -1;
	}
}
