// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A per-machine binary archive of path tracing's ray and composition pipelines (mcopt.shade.ptgi.test.archive, off by
// default; GiWarmUp opens and saves it). Included once, by mcgipixel.m, before giComposeBuild. With no archive open
// (giArchive nil, always unless the switch is on) every function here is the plain call it wraps.
//
// Open, each pipeline the tracer and the warm-up build names the archive in its descriptor (binaryArchives), so Metal takes
// its GPU code from the file when it is there, and afterwards adds it (addCompute/RenderPipelineFunctionsWithDescriptor);
// GiWarmUp writes the file back once it grew. Apple's documentation: an archive that does not match the GPU or the OS build
// is not an error, Metal compiles as without it, and an OS update may invalidate its binaries (they are then compiled again
// from the Metal IR it keeps). The file's name carries the shader source's hash, the GPU's name and the OS build, so a mod
// or macOS update starts a new file rather than reading a stale one. tools/shade/giwarm measures whether it helps.
static os_unfair_lock giArchiveLock = OS_UNFAIR_LOCK_INIT;
static _Atomic int giArchiveAdded; // pipelines added since the last save

static void giArchiveAddCompute(MTLComputePipelineDescriptor *desc) {
	os_unfair_lock_lock(&giArchiveLock);
	if ([giArchive addComputePipelineFunctionsWithDescriptor:desc error:NULL]) atomic_fetch_add(&giArchiveAdded, 1);
	os_unfair_lock_unlock(&giArchiveLock);
}
// (Metal's add returns success for a pipeline the archive already holds: a second launch with a complete archive counted
// every pipeline it built as added, 104 at quality in tools/shade/giwarm, and wrote the file again. So each is looked up in
// the archive first, MTLPipelineOptionFailOnBinaryArchiveMiss, and compiled and added only when that misses; giRayCreate
// likewise.)
static id<MTLRenderPipelineState> giArchiveRender(id<MTLDevice> device, MTLRenderPipelineDescriptor *pd, NSError **error) {
	id<MTLBinaryArchive> archive = giArchive;
	if (archive) pd.binaryArchives = @[archive];
	id<MTLRenderPipelineState> pipeline = archive ? [device newRenderPipelineStateWithDescriptor:pd options:MTLPipelineOptionFailOnBinaryArchiveMiss
	                                                                                 reflection:nil error:NULL] : nil;
	if (pipeline) return pipeline;
	pipeline = [device newRenderPipelineStateWithDescriptor:pd error:error];
	if (archive && pipeline) {
		os_unfair_lock_lock(&giArchiveLock);
		if ([archive addRenderPipelineFunctionsWithDescriptor:pd error:NULL]) atomic_fetch_add(&giArchiveAdded, 1);
		os_unfair_lock_unlock(&giArchiveLock);
	}
	return pipeline;
}

static NSString *giArchivePath(id<MTLDevice> device, const char *dir, const char *sourceHash) {
	NSString *os = NSProcessInfo.processInfo.operatingSystemVersionString; // "Version 27.2 (Build 26B123)"
	NSMutableString *key = [NSMutableString stringWithFormat:@"ptgi-%s-%@-%@", sourceHash, device.name, os];
	NSCharacterSet *keep = [NSCharacterSet alphanumericCharacterSet];
	for (NSUInteger i = 0; i < key.length; i++)
		if (![keep characterIsMember:[key characterAtIndex:i]] && [key characterAtIndex:i] != '-')
			[key replaceCharactersInRange:NSMakeRange(i, 1) withString:@"_"];
	return [[NSString stringWithUTF8String:dir] stringByAppendingPathComponent:[key stringByAppendingString:@".binarchive"]];
}
static NSString *giArchiveFile;

// Opens (or starts) this machine's archive in dir for a shader source with this hash. 1 if one was read from disk, 2 if a
// new empty one was started (none there, or it could not be read), 0 if none is open. Once per process; before any
// pipeline is built with it.
int mc_gipixel_archive_open(const char *dir, const char *sourceHash) {
	@autoreleasepool {
		if (giArchive) return 1;
		id<MTLDevice> device = MTLCreateSystemDefaultDevice();
		if (!device || !dir || !sourceHash) return 0;
		NSString *path = giArchivePath(device, dir, sourceHash);
		[[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
		// Archives for another shader source, GPU or OS build are never read again: deleted, so they do not pile up.
		for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:path.stringByDeletingLastPathComponent error:NULL])
			if ([name hasPrefix:@"ptgi-"] && ([name hasSuffix:@".binarchive"] || [name hasSuffix:@".binarchive.tmp"]) && ![name isEqualToString:path.lastPathComponent])
				[[NSFileManager defaultManager] removeItemAtPath:[path.stringByDeletingLastPathComponent stringByAppendingPathComponent:name] error:NULL];
		MTLBinaryArchiveDescriptor *d = [[MTLBinaryArchiveDescriptor new] autorelease];
		int result = 2;
		id<MTLBinaryArchive> archive = nil;
		if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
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
		[device release];
		if (!archive) return 0;
		giArchiveFile = [path retain];
		giArchive = archive; // (kept for the process's life: pipelines being built may name it)
		return result;
	}
}

// Writes the archive back if pipelines were added since it was read or last written: to a temporary file, then renamed
// over the old one. The number of pipelines it added, 0 if there was nothing to write, -1 on failure. Any thread.
int mc_gipixel_archive_save(void) {
	@autoreleasepool {
		if (!giArchive || !atomic_load(&giArchiveAdded)) return 0;
		os_unfair_lock_lock(&giArchiveLock);
		int added = atomic_exchange(&giArchiveAdded, 0);
		NSString *temporary = [giArchiveFile stringByAppendingString:@".tmp"];
		NSError *error = nil;
		bool ok = [giArchive serializeToURL:[NSURL fileURLWithPath:temporary] error:&error];
		os_unfair_lock_unlock(&giArchiveLock);
		if (ok) ok = rename(temporary.fileSystemRepresentation, giArchiveFile.fileSystemRepresentation) == 0;
		if (!ok) {
			unlink(temporary.fileSystemRepresentation);
			fprintf(stderr, "[mcopt] GI binary archive not written: %s\n", error.localizedDescription.UTF8String ?: "rename failed");
			return -1;
		}
		return added;
	}
}
