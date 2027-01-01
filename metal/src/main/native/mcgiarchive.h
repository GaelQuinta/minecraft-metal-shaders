// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A per-machine binary archive of path tracing's ray and composition pipelines (mcopt.shade.ptgi.test.archive).
// Off by default since 18 December 2026: on macOS 27.2 every MTLBinaryArchive given a pipeline makes a working folder
// (gpuarchiver-*, in com.apple.gpuarchiver under the process's cache folder) as large as what it holds, and Metal removes it
// neither when the archive is released or serialized nor when the process exits, cleanly or by a signal (a test program,
// five ways). Here that is one folder a session, two when a file read is written anew, hundreds of MB each.
// GiWarmUp opens it in the background. Until it is published every function here is the plain call it wraps.
//
// Open, each pipeline the tracer and the warm-up build names the archive in its descriptor (binaryArchives), so Metal takes
// its GPU code from the file when it is there, and afterwards adds it (addCompute/RenderPipelineFunctionsWithDescriptor);
// GiWarmUp writes the file back once it grew. Apple's documentation: an archive that does not match the GPU or the OS build
// is not an error, Metal compiles as without it, and an OS update may invalidate its binaries (they are then compiled again
// from the Metal IR it keeps). The file's name carries the shader source's hash, the GPU's name and the OS build, so a mod
// or macOS update starts a new file rather than reading a stale one. tools/shade/giwarm measures whether it helps.
//
// A file read is written anew (13 December 2026). An archive read from its file and then given a composition (render)
// pipeline cannot be written again (macOS 27.2, M4 Pro: "Failed to generate machO ... cannot pack ... expecting 'fragment'
// stage", and "Nothing to serialize" after that), so the file only ever held what the session that started it saved. A
// session that read it notes each pipeline it takes from the archive or adds to it, once per pipeline (giArchiveKey); its
// save makes a new, empty archive, adds the noted pipelines with the read one named so Metal copies their binaries rather
// than compiling them, writes that in place of the file and goes on with it. What the session did not ask for leaves the
// file; the title screen's warm-up asks for every level's pipelines. A failed save keeps the notes and the count for the next one; GI_ARCHIVE_TRIES failures in a row suspend
// writes for the session. The temporary file is this process's own (<file>.<pid>.tmp); an open removes those of processes
// no longer running.
#include <errno.h>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>

// The limit holds the largest warm-up there can be: its list ends at GI_WARM_MAX pipelines, of about 0.65 MB each.
enum { GI_ARCHIVE_MAX_BYTES = 1024 * 1024 * 1024, GI_ARCHIVE_TRIES = 3 };
static os_unfair_lock giArchiveLock = OS_UNFAIR_LOCK_INIT;
static _Atomic int giArchiveAdded; // pipelines added since the last save
static bool giArchiveSuspended; // oversized output or failed saves: stop growing or serializing this session's archive
static bool giArchiveSaving; // serialize concurrent mc_gipixel_archive_save callers across the unlocked rewrite step
static int giArchiveFailures; // saves failed in a row
static NSMutableDictionary *giArchiveUsed; // a file read, until it is written anew: the session's pipelines (descriptor copies) by key
static long long giArchiveReadBytes; // the file's size when read
static double giArchiveAnew[4]; // mc_gipixel_archive_anew

// What identifies a pipeline across builds: its kernel and ray flags, or GI_WARM_COMPOSE's 0xff and its composition key
// (Metal's descriptors compare their functions by object, and every build specializes new ones).
static NSString *giArchiveKey(uint32_t kind, uint64_t flags) {
	return [NSString stringWithFormat:@"%x %llx", kind, (unsigned long long)flags];
}
static bool giArchiveAdd(id<MTLBinaryArchive> archive, id desc) {
	return [desc isKindOfClass:[MTLComputePipelineDescriptor class]] ? [archive addComputePipelineFunctionsWithDescriptor:desc error:NULL]
	                                                                  : [archive addRenderPipelineFunctionsWithDescriptor:desc error:NULL];
}
// A pipeline built with the archive named: compiled (it missed) and added, or taken from it (added too if that archive has
// since been written anew without it); noted while a rewrite is due (a nil key, from a test fixture: not noted).
static void giArchiveKeep(id desc, NSString *key, bool compiled) {
	os_unfair_lock_lock(&giArchiveLock);
	id<MTLBinaryArchive> archive = atomic_load_explicit(&giArchive, memory_order_acquire);
	if (!giArchiveSuspended && (compiled || ![[desc binaryArchives] containsObject:archive]) && giArchiveAdd(archive, desc))
		atomic_fetch_add(&giArchiveAdded, 1);
	if (giArchiveUsed && key && !giArchiveUsed[key]) giArchiveUsed[key] = [[desc copy] autorelease];
	os_unfair_lock_unlock(&giArchiveLock);
}
// (Metal's add returns success for a pipeline the archive already holds: a second launch with a complete archive counted
// every pipeline it built as added, 104 at quality in tools/shade/giwarm, and wrote the file again. So each is looked up in
// the archive first, MTLPipelineOptionFailOnBinaryArchiveMiss, and compiled and added only when that misses; giRayCreate
// likewise.)
static id<MTLRenderPipelineState> giArchiveRender(id<MTLDevice> device, MTLRenderPipelineDescriptor *pd, NSString *key, NSError **error) {
	id<MTLBinaryArchive> archive = atomic_load_explicit(&giArchive, memory_order_acquire);
	if (archive) pd.binaryArchives = @[archive];
	id<MTLRenderPipelineState> pipeline = archive ? [device newRenderPipelineStateWithDescriptor:pd options:MTLPipelineOptionFailOnBinaryArchiveMiss
	                                                                                 reflection:nil error:NULL] : nil;
	if (pipeline) {
		giArchiveKeep(pd, key, false);
		return pipeline;
	}
	pipeline = [device newRenderPipelineStateWithDescriptor:pd error:error];
	if (archive && pipeline) giArchiveKeep(pd, key, true);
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
// The save's temporary file: this process's own, so two games on one folder never rename each other's half-written file.
static NSString *giArchiveTemporary(void) {
	return [giArchiveFile stringByAppendingFormat:@".%d.tmp", (int)getpid()];
}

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
		// Archives for another shader source, GPU or OS build are never read again: deleted, so they do not pile up. A save's
		// temporary file (<archive>.<pid>.tmp, or an older build's <archive>.tmp) goes once its process no longer runs.
		for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:NULL]) {
			if (![name hasPrefix:@"ptgi-"]) continue;
			if ([name hasSuffix:@".tmp"] && [name rangeOfString:@".binarchive."].location != NSNotFound) {
				int pid = name.stringByDeletingPathExtension.pathExtension.intValue;
				if (pid > 0 && pid != getpid() && (kill(pid, 0) == 0 || errno == EPERM)) continue; // (another game's save in progress)
			} else if (![name hasSuffix:@".binarchive"] || [name isEqualToString:path.lastPathComponent]) {
				continue;
			}
			unlink([directory stringByAppendingPathComponent:name].fileSystemRepresentation);
		}
		MTLBinaryArchiveDescriptor *d = [[MTLBinaryArchiveDescriptor new] autorelease];
		int result = 2;
		id<MTLBinaryArchive> archive = nil;
		if (exists && st.st_size > 0 && st.st_size <= GI_ARCHIVE_MAX_BYTES) {
			d.url = [NSURL fileURLWithPath:path];
			NSError *error = nil;
			archive = [device newBinaryArchiveWithDescriptor:d error:&error];
			if (archive) {
				result = 1;
				giArchiveUsed = [NSMutableDictionary new]; // (written anew, not extended: see the top)
				giArchiveReadBytes = st.st_size;
			} else fprintf(stderr, "[mcopt] GI binary archive unreadable, starting a new one: %s\n", error.localizedDescription.UTF8String ?: "?");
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

// Writes the archive back if pipelines were added since it was read or last written: to this process's temporary file, then
// renamed over the old one under the lock; for a file read this session, a new archive of the pipelines the session used
// (see the top). The number of pipelines it added, 0 if there was nothing to write, -1 on failure. Any thread.
int mc_gipixel_archive_save(void) {
	@autoreleasepool {
		id<MTLBinaryArchive> archive = atomic_load_explicit(&giArchive, memory_order_acquire);
		if (!archive) return 0;
		os_unfair_lock_lock(&giArchiveLock);
		if (!atomic_load(&giArchiveAdded) || giArchiveSuspended || giArchiveSaving) {
			os_unfair_lock_unlock(&giArchiveLock);
			return 0;
		}
		giArchiveSaving = true;
		NSDictionary *used = [giArchiveUsed autorelease];
		if (used) giArchiveUsed = [NSMutableDictionary new]; // (noted meanwhile: copied below, under the lock)
		os_unfair_lock_unlock(&giArchiveLock);
		// The rewrite's copy, outside the lock (pipelines go on being taken and added meanwhile): each with the read archive
		// named, so Metal copies its binary. The notes are left unchanged, for a retry if the write fails.
		double t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
		id<MTLBinaryArchive> anew = used ? [[archive.device newBinaryArchiveWithDescriptor:[[MTLBinaryArchiveDescriptor new] autorelease] error:NULL] autorelease] : nil;
		__block int kept = 0;
		void (^copy)(NSDictionary *) = ^(NSDictionary *notes) {
			for (NSString *key in notes) {
				if (notes != used && used[key]) continue;
				id desc = [[notes[key] copy] autorelease];
				[desc setBinaryArchives:@[archive]];
				kept += giArchiveAdd(anew, desc);
			}
		};
		if (anew) copy(used);
		os_unfair_lock_lock(&giArchiveLock);
		if (anew) copy(giArchiveUsed);
		int added = atomic_load(&giArchiveAdded);
		NSString *temporary = giArchiveTemporary();
		const char *tmp = temporary.fileSystemRepresentation;
		NSError *error = nil;
		struct stat st;
		bool written = (used ? anew != nil : true) && (unlink(tmp) == 0 || errno == ENOENT) &&
		               [(anew ?: archive) serializeToURL:[NSURL fileURLWithPath:temporary] error:&error];
		bool regular = lstat(tmp, &st) == 0 && S_ISREG(st.st_mode);
		if (regular && st.st_size > GI_ARCHIVE_MAX_BYTES) giArchiveSuspended = true;
		bool ok = written && regular && st.st_size > 0 && !giArchiveSuspended && rename(tmp, giArchiveFile.fileSystemRepresentation) == 0;
		if (ok) {
			atomic_store(&giArchiveAdded, 0);
			giArchiveFailures = 0;
			if (anew) {
				// (from now on the session adds to the new archive, written as one started empty; the read one stays alive,
				// unreleased: pipelines being built may name it)
				atomic_store_explicit(&giArchive, [anew retain], memory_order_release);
				[giArchiveUsed release];
				giArchiveUsed = nil;
				giArchiveAnew[0] = giArchiveReadBytes / 1048576.0;
				giArchiveAnew[1] = st.st_size / 1048576.0;
				giArchiveAnew[2] = kept;
				giArchiveAnew[3] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9 - t0;
			}
		} else {
			unlink(tmp);
			if (++giArchiveFailures >= GI_ARCHIVE_TRIES) giArchiveSuspended = true;
			if (giArchiveSuspended) {
				[giArchiveUsed release];
				giArchiveUsed = nil;
			} else if (used) {
				for (NSString *key in used) if (!giArchiveUsed[key]) giArchiveUsed[key] = used[key]; // (for the next save's rewrite)
			}
			fprintf(stderr, "[mcopt] GI binary archive not written: %s%s\n", regular && st.st_size > GI_ARCHIVE_MAX_BYTES ? "over its size limit" :
			        (error.localizedDescription.UTF8String ?: "temporary file check or rename failed"), giArchiveSuspended ? "; writes suspended" : "");
		}
		giArchiveSaving = false;
		os_unfair_lock_unlock(&giArchiveLock);
		return ok ? added : -1;
	}
}
// The last rewrite of a file read (see the top), for GiWarmUp's log line: MiB before and after, pipelines kept, seconds; 1
// if one happened since the last call (and clears that), else 0.
int mc_gipixel_archive_anew(double *out) {
	os_unfair_lock_lock(&giArchiveLock);
	bool anew = giArchiveAnew[1] > 0;
	if (anew) for (int i = 0; i < 4; i++) out[i] = giArchiveAnew[i];
	giArchiveAnew[1] = 0;
	os_unfair_lock_unlock(&giArchiveLock);
	return anew;
}
