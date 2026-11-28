//
//  GYDataContext.m
//  GYDataCenter
//
//  Created by 佘泽坡 on 6/29/16.
//  Copyright © 2016 佘泽坡. All rights reserved.
//

#import "GYDataContext.h"
#import "GYDCUtilities.h"
#import "GYModelObjectProtocol.h"
#import <objc/runtime.h>
#import <UIKit/UIKit.h>

@interface GYDataContextQueue : NSObject

@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSMutableDictionary *cache;

- (instancetype)initWithDBName:(NSString *)dbName;

- (void)dispatchSync:(dispatch_block_t)block;
- (void)dispatchAsync:(dispatch_block_t)block;

@end

@implementation GYDataContextQueue

static const void * const kDispatchQueueSpecificKey = &kDispatchQueueSpecificKey;

- (instancetype)initWithDBName:(NSString *)dbName {
    if (self = [super init]) {
        _cache = [[NSMutableDictionary alloc] init];
        _queue = dispatch_queue_create([[NSString stringWithFormat:@"GYDataCenter.%@", dbName] UTF8String], NULL);
        dispatch_queue_set_specific(_queue, kDispatchQueueSpecificKey, (__bridge void *)self, NULL);
    }
    return self;
}

- (void)dispatchSync:(dispatch_block_t)block {
    GYDataContextQueue *currentQueue = (__bridge id)dispatch_get_specific(kDispatchQueueSpecificKey);
    if (currentQueue == self) {
        block();
    } else {
        dispatch_sync(_queue, block);
    }
}

- (void)dispatchAsync:(dispatch_block_t)block {
    GYDataContextQueue *currentQueue = (__bridge id)dispatch_get_specific(kDispatchQueueSpecificKey);
    if (currentQueue == self) {
        block();
    } else {
        dispatch_async(_queue, block);
    }
}

@end

@interface GYDataContext ()<GYDBCache>

@property (nonatomic, strong) GYDBRunner *dbRunner;
@property (nonatomic, strong) NSMutableDictionary *dataCenterQueues;

- (void)storeObject:(id<GYModelObjectProtocol>)object
            ofClass:(Class<GYModelObjectProtocol>)modelClass
            inCache:(NSMutableDictionary *)cache;
- (id)evictObjectForKey:(id)key fromCache:(NSMutableDictionary *)cache;
- (void)evictAllObjectsInQueue:(GYDataContextQueue *)queue;

@end

@implementation GYDataContext

#pragma mark - Initialization

+ (GYDataContext *)sharedInstance {
    static GYDataContext *sharedInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedInstance = [[GYDataContext alloc] init];
    });
    
    return sharedInstance;
}

- (instancetype)init {
    if (self = [super init]) {
        _dbRunner = [GYDBRunner sharedInstanceWithCacheDelegate:self];
        _dataCenterQueues = [[NSMutableDictionary alloc] init];
        
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(didReceiveMemoryWarning)
                                                     name:UIApplicationDidReceiveMemoryWarningNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(synchronizeAllData)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - Interfaces

- (id)getObject:(Class<GYModelObjectProtocol>)modelClass
     properties:(NSArray *)properties
     primaryKey:(id)primaryKey {
    NSAssert([modelClass primaryKey], @"This method is for class that has a primary key.");
    if (!primaryKey) {
        NSAssert(NO, @"primaryKey cannot be nil");
        return nil;
    }
    
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    __block id object = nil;
    [queue dispatchSync:^{
        NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:modelClass];
        object = [cache objectForKey:primaryKey];
        if (!object || ((id<GYModelObjectProtocol>)object).isFault) {
            NSString *where = [self whereIdSqlForClass:modelClass];
            NSArray *objects = [self.dbRunner objectsOfClass:modelClass
                                                  properties:properties
                                                       where:where
                                                   arguments:@[primaryKey]];
            object = [objects firstObject];
            if (object && !properties.count) {
                [self storeObject:object ofClass:modelClass inCache:cache];
            }
        }
    }];
    return object;
}

- (NSArray *)getObjects:(Class<GYModelObjectProtocol>)modelClass
             properties:(NSArray *)properties
                  where:(NSString *)where
              arguments:(NSArray *)arguments {
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    __block NSArray *result;
    [queue dispatchSync:^{
        result = [self.dbRunner objectsOfClass:modelClass
                                    properties:properties
                                         where:where
                                     arguments:arguments];
        if (!properties.count) {
            NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:modelClass];
            if (cache) {
                for (id<GYModelObjectProtocol> object in result) {
                    if (!object.isCacheHit) {
                        [self storeObject:object ofClass:modelClass inCache:cache];
                    }
                }
            }
        }
    }];
    return result;
}

- (NSArray *)getObjects:(Class<GYModelObjectProtocol>)leftClass
             properties:(NSArray *)leftProperties
                objects:(Class<GYModelObjectProtocol>)rightClass
             properties:(NSArray *)rightProperties
               joinType:(GYSQLJoinType)joinType
          joinCondition:(NSString *)joinCondition
                  where:(NSString *)where
              arguments:(NSArray *)arguments {
    GYDataContextQueue *queue = [self queueForDBName:[leftClass dbName]];
    __block NSArray *result;
    [queue dispatchSync:^{
        result = [self.dbRunner objectsOfClass:leftClass
                                    properties:leftProperties
                                    rightClass:rightClass
                                    properties:rightProperties
                                      joinType:joinType
                                 joinCondition:joinCondition
                                          where:where
                                     arguments:arguments];
        if (!leftProperties.count) {
            NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:leftClass];
            if (cache) {
                NSArray *objects = [result firstObject];
                for (id<GYModelObjectProtocol> object in objects) {
                    if (!object.isCacheHit) {
                        [self storeObject:object ofClass:leftClass inCache:cache];
                    }
                }
            }
        }
        if (!rightProperties.count) {
            NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:rightClass];
            if (cache) {
                NSArray *objects = [result objectAtIndex:1];
                for (id<GYModelObjectProtocol> object in objects) {
                    if (!object.isCacheHit) {
                        [self storeObject:object ofClass:rightClass inCache:cache];
                    }
                }
            }
        }
    }];
    return result;
}

- (NSArray *)getIds:(Class<GYModelObjectProtocol>)modelClass
              where:(NSString *)where
          arguments:(NSArray *)arguments {
    NSAssert([modelClass primaryKey], @"This method is for class that has a primary key.");
    
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    __block NSArray *result;
    [queue dispatchSync:^{
        result = [self.dbRunner idsOfClass:modelClass
                                     where:where
                                 arguments:arguments];
    }];
    return result;
}

- (NSNumber *)aggregate:(Class<GYModelObjectProtocol>)modelClass
               function:(NSString *)function
                  where:(NSString *)where
              arguments:(NSArray *)arguments {
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    __block NSNumber *result;
    [queue dispatchSync:^{
        result = [self.dbRunner aggregateOfClass:modelClass
                                        function:function
                                           where:where
                                       arguments:arguments];
    }];
    return result;
}

- (void)saveObject:(id<GYModelObjectProtocol>)object {
    if (!object) {
        NSAssert(NO, @"Object cannot be nil");
        return;
    }
    if (object.isFault) {
        // The runner refuses to save it, so do not let it into the cache either.
        NSLog(@"DB Error: Refusing to save fault object of class %@.",
              NSStringFromClass([object class]));
        NSAssert(NO, @"Cannot save a fault object.");
        return;
    }
    
    Class<GYModelObjectProtocol> modelClass = [object class];
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    
    [queue dispatchSync:^{
        if (object.isSaving) {
            return;
        }
        [(id)object setValue:@YES forKey:@"saving"];
        BOOL saved = [self.dbRunner saveObject:object];
        if (saved) {
            NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:modelClass];
            if (cache) {
                [self storeObject:object ofClass:modelClass inCache:cache];
            }
        }
        [(id)object setValue:@NO forKey:@"saving"];
    }];
}

- (void)deleteObject:(Class<GYModelObjectProtocol>)modelClass
          primaryKey:(id)primaryKey {
    NSAssert([modelClass primaryKey], @"This method is for class that has a primary key.");
    if (!primaryKey) {
        NSAssert(NO, @"primaryKey cannot be nil");
        return;
    }
    
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    
    [queue dispatchSync:^{
        NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:modelClass];
        id object = [self evictObjectForKey:primaryKey fromCache:cache];
        if (object) {
            [object setValue:@YES forKey:@"deleted"];
        }
        NSString *where = [self whereIdSqlForClass:modelClass];
        [self.dbRunner deleteClass:modelClass
                             where:where
                         arguments:@[primaryKey]];
    }];
}

- (void)deleteObjects:(Class<GYModelObjectProtocol>)modelClass
                where:(NSString *)where
            arguments:(NSArray *)arguments {
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    
    [queue dispatchAsync:^{
        NSArray *ids = [self.dbRunner idsOfClass:modelClass
                                           where:where
                                       arguments:arguments];
        NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:modelClass];
        if (cache) {
            for (id singleId in ids) {
                id object = [self evictObjectForKey:singleId fromCache:cache];
                if (object) {
                    [object setValue:@YES forKey:@"deleted"];
                }
            }
        }
        [self.dbRunner deleteClass:modelClass
                             where:where
                         arguments:arguments];
    }];
}

- (void)updateObject:(Class<GYModelObjectProtocol>)modelClass
                 set:(NSDictionary *)set
          primaryKey:(id)primaryKey {
    NSAssert([modelClass primaryKey], @"This method is for class that has a primary key.");
    if (!primaryKey) {
        NSAssert(NO, @"primaryKey cannot be nil");
        return;
    }
    
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];

    [queue dispatchSync:^{
        if (![self setHasUpdatableValues:set forClass:modelClass]) {
            NSLog(@"DB Warning: updateObject: the set contains only the primary key; nothing to update.");
            return;
        }

        NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:modelClass];
        id cachedObject = [cache objectForKey:primaryKey];

        NSString *where = [self whereIdSqlForClass:modelClass];
        NSInteger affectedRows = [self.dbRunner updateClass:modelClass
                                                        set:set
                                                      where:where
                                                  arguments:@[primaryKey]];
        if (affectedRows < 0) {
            // The UPDATE failed (already logged). The cached object still
            // matches the database, so keep it.
            return;
        }
        if (affectedRows == 0) {
            // The row no longer exists; drop the ghost entry.
            [self evictObjectForKey:primaryKey fromCache:cache];
            return;
        }
        if (cachedObject && !((id<GYModelObjectProtocol>)cachedObject).isFault) {
            // Apply the same values SQLite just wrote, instead of evicting:
            // eviction loses the one-instance-per-row guarantee, and reloading
            // would not see uncommitted writes in other transactions.
            [self applySet:set toObject:cachedObject ofClass:modelClass];
        } else {
            // No instance, or only a fault that does not know the new values.
            [self evictObjectForKey:primaryKey fromCache:cache];
        }
    }];
}

- (id)updateAndReturnObject:(Class<GYModelObjectProtocol>)modelClass
                        set:(NSDictionary *)set
                 primaryKey:(id)primaryKey {
    NSAssert([modelClass primaryKey], @"This method is for class that has a primary key.");
    if (!primaryKey) {
        NSAssert(NO, @"primaryKey cannot be nil");
        return nil;
    }
    
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    
    __block id result = nil;
    [queue dispatchSync:^{
        NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:modelClass];
        result = [cache objectForKey:primaryKey];

        NSString *where = [self whereIdSqlForClass:modelClass];
        NSArray *arguments = @[primaryKey];

        if (![self setHasUpdatableValues:set forClass:modelClass]) {
            // The primary key is never updated, so a set that contains only it
            // is a no-op, not a failure. Return the existing object unchanged.
            NSLog(@"DB Warning: updateAndReturnObject: the set contains only the primary key; nothing to update.");
            if (!result) {
                result = [self.dbRunner objectsOfClass:modelClass
                                           properties:nil
                                                where:where
                                            arguments:arguments].firstObject;
                [self storeObject:result ofClass:modelClass inCache:cache];
            }
            return;
        }

        NSInteger affectedRows = [self.dbRunner updateClass:modelClass
                                                        set:set
                                                      where:where
                                                  arguments:arguments];

        if (affectedRows < 0) {
            // The UPDATE failed (already logged). Keep the cache untouched and
            // do not pretend the values were saved.
            result = nil;
        } else if (result && affectedRows == 0) {
            // The row no longer exists, so the cached instance is stale. Never
            // expose values that were not persisted (and drop the ghost entry).
            [self evictObjectForKey:primaryKey fromCache:cache];
            result = nil;
        } else if (result && !((id<GYModelObjectProtocol>)result).isFault) {
            // Update the cached instance in place instead of replacing it with a
            // copy: a copy breaks the one-instance-per-row guarantee, and copying
            // a fault would fabricate values for the columns it never loaded.
            [self applySet:set toObject:result ofClass:modelClass];
        } else {
            // No cached object, or only a fault: load the row the update just
            // produced and cache that instance.
            result = [self.dbRunner objectsOfClass:modelClass
                                        properties:nil
                                             where:where
                                         arguments:arguments].firstObject;
            [self storeObject:result ofClass:modelClass inCache:cache];
        }
    }];
    return result;
}

- (void)updateObjects:(Class<GYModelObjectProtocol>)modelClass
                  set:(NSDictionary *)set
                where:(NSString *)where
            arguments:(NSArray *)arguments {
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    
    [queue dispatchAsync:^{
        if (![self setHasUpdatableValues:set forClass:modelClass]) {
            NSLog(@"DB Warning: updateObjects: the set contains only the primary key; nothing to update.");
            return;
        }

        NSString *simplifiedWhere = where;
        NSArray *simplifiedArguments = arguments;

        NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:modelClass];
        NSArray *ids = nil;
        if (cache) {
            ids = [self.dbRunner idsOfClass:modelClass
                                      where:where
                                  arguments:arguments];
            if (!ids.count) return;
            if (ids.count == 1) {
                simplifiedWhere = [self whereIdSqlForClass:modelClass];
                simplifiedArguments = ids;
            }
        }

        NSInteger affectedRows = [self.dbRunner updateClass:modelClass
                                                        set:set
                                                      where:simplifiedWhere
                                                  arguments:simplifiedArguments];
        if (!ids.count) {
            return;
        }

        if (affectedRows < 0 || (NSUInteger)affectedRows != ids.count) {
            // The UPDATE failed, or it touched a different number of rows than
            // were collected (a concurrent write). The new values are unknown,
            // so drop the entries instead of keeping stale instances.
            for (id singleId in ids) {
                [self evictObjectForKey:singleId fromCache:cache];
            }
            return;
        }

        for (id singleId in ids) {
            id object = [cache objectForKey:singleId];
            if (object && !((id<GYModelObjectProtocol>)object).isFault) {
                [self applySet:set toObject:object ofClass:modelClass];
            } else {
                [self evictObjectForKey:singleId fromCache:cache];
            }
        }
    }];
}

- (void)saveRelationshipsForClass:(Class)modelClass
                            inSet:(NSDictionary *)set {
    NSDictionary *propertyTypes = [modelClass propertyTypes];
    for (NSString *property in set.allKeys) {
        GYPropertyType propertyType = [[propertyTypes objectForKey:property] unsignedIntegerValue];
        if (propertyType == GYPropertyTypeRelationship) {
            [self saveObject:[set objectForKey:property]];
        }
    }
}

- (BOOL)inTransaction:(dispatch_block_t)block
               dbName:(NSString *)dbName {
    GYDataContextQueue *queue = [self queueForDBName:dbName];
    __block BOOL committed = YES;
    [queue dispatchSync:^{
        [self.dbRunner beginTransactionForDbName:dbName];
        @try {
            block();
        } @catch (NSException *exception) {
            // Without this, a throwing block leaves the transaction open and the
            // auto-commit timer suspended, so every later write silently joins a
            // transaction that is never committed.
            [self.dbRunner rollbackTransactionForDbName:dbName];
            // Objects changed inside the block (including newly saved ones) now
            // differ from the database. Drop every table cache of this dbName so
            // later reads come from the database instead of uncommitted state.
            [self evictAllObjectsInQueue:queue];
            @throw;
        }
        BOOL rolledBack = [self.dbRunner commitTransactionForDbName:dbName];
        if (rolledBack) {
            // The transaction was discarded because a nested block failed; the
            // cached objects now hold values that were never committed.
            [self evictAllObjectsInQueue:queue];
            committed = NO;
        }
    }];
    return committed;
}

- (void)vacuumAllDBs {
    [self.dbRunner vacuumAllDBs];
}

- (void)synchronizeAllData {
    NSDictionary *dataCenterQueues;
    @synchronized(self.dataCenterQueues) {
        dataCenterQueues = [self.dataCenterQueues copy];
    }
    for (NSString *dbName in dataCenterQueues.allKeys) {
        GYDataContextQueue *queue = [dataCenterQueues objectForKey:dbName];
        [queue dispatchSync:^{
            // Keep the cache when synchronization was deferred, so objects that
            // belong to an open transaction are not dropped from the identity map.
            if ([self.dbRunner synchronizeDB:dbName]) {
                [self evictAllObjectsInQueue:queue];
            }
        }];
    }
}

- (void)didReceiveMemoryWarning {
    NSArray *queues;
    @synchronized(self.dataCenterQueues) {
        queues = self.dataCenterQueues.allValues;
    }
    for (GYDataContextQueue *queue in queues) {
        [queue dispatchSync:^{
            for (NSMutableDictionary *tableCache in queue.cache.allValues) {
                if (!tableCache.count) continue;
                @autoreleasepool {
                    if ([[[[tableCache allValues] firstObject] class] cacheLevel] != GYCacheLevelDefault) continue;
                }
                for (id key in tableCache.allKeys) {
                    id object = [tableCache objectForKey:key];
                    if (CFGetRetainCount((__bridge CFTypeRef)object) == 2) {
                        [self evictObjectForKey:key fromCache:tableCache];
                    }
                }
            }
        }];
    }
}

#pragma mark - GYDBCache

- (id)objectOfClass:(Class<GYModelObjectProtocol>)modelClass id:(id)objectId {
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:modelClass];
    id object = [cache objectForKey:objectId];
    [object setValue:@YES forKey:@"cacheHit"];
    return object;
}

- (void)cacheObject:(id<GYModelObjectProtocol>)modelObject {
    Class modelClass = [modelObject class];
    GYDataContextQueue *queue = [self queueForDBName:[modelClass dbName]];
    NSMutableDictionary *cache = [self tableCacheFromDBCache:queue.cache class:modelClass];
    [self storeObject:modelObject ofClass:modelClass inCache:cache];
}

#pragma mark - Utilities

- (BOOL)setHasUpdatableValues:(NSDictionary *)set
                     forClass:(Class<GYModelObjectProtocol>)modelClass {
    NSString *objectPrimaryKey = [modelClass primaryKey];
    for (NSString *key in set) {
        if (!objectPrimaryKey || ![key isEqualToString:objectPrimaryKey]) {
            return YES;
        }
    }
    return NO;
}

- (void)applySet:(NSDictionary *)set
        toObject:(id<GYModelObjectProtocol>)object
         ofClass:(Class<GYModelObjectProtocol>)modelClass {
    NSString *objectPrimaryKey = [modelClass primaryKey];
    NSDictionary *propertyTypes = [modelClass propertyTypes];
    for (NSString *key in set) {
        // The primary key is never updated (updateClass ignores it), so applying
        // it here would desync the cache key from the instance.
        if (objectPrimaryKey && [key isEqualToString:objectPrimaryKey]) {
            continue;
        }
        id value = [set objectForKey:key];
        if (value == [NSNull null]) {
            GYPropertyType propertyType = [[propertyTypes objectForKey:key] unsignedIntegerValue];
            // A scalar property cannot take nil through KVC; mirror the zero
            // that a NULL scalar column reads back as.
            value = [GYDCUtilities isScalarPropertyType:propertyType] ? @(0) : nil;
        }
        [(id)object setValue:value forKey:key];
    }
}

- (void)storeObject:(id<GYModelObjectProtocol>)object
            ofClass:(Class<GYModelObjectProtocol>)modelClass
            inCache:(NSMutableDictionary *)cache {
    if (!cache || !object) {
        return;
    }
    NSString *primaryKey = [modelClass primaryKey];
    if (!primaryKey) {
        return;
    }
    id objectId = [(id)object valueForKey:primaryKey];
    if (!objectId || objectId == [NSNull null]) {
        // Rows without a primary key (e.g. the absent side of a LEFT JOIN)
        // cannot be looked up, so they must not enter the cache.
        return;
    }
    id existing = [cache objectForKey:objectId];
    if (existing && existing != object) {
        // The displaced instance is no longer in the cache; reset the flag so
        // that a later query does not mistake it for a cache hit.
        [existing setValue:@NO forKey:@"cacheHit"];
    }
    [cache setObject:object forKey:objectId];
}

- (id)evictObjectForKey:(id)key fromCache:(NSMutableDictionary *)cache {
    if (!cache || !key) {
        return nil;
    }
    id object = [cache objectForKey:key];
    if (!object) {
        return nil;
    }
    [cache removeObjectForKey:key];
    // cacheHit means "this instance is already in the cache during the current
    // query"; once evicted it must not suppress re-caching of a new instance.
    [object setValue:@NO forKey:@"cacheHit"];
    return object;
}

- (void)evictAllObjectsInQueue:(GYDataContextQueue *)queue {
    NSDictionary *tables = [queue.cache copy];
    for (NSMutableDictionary *tableCache in tables.allValues) {
        for (id object in tableCache.allValues) {
            [object setValue:@NO forKey:@"cacheHit"];
        }
    }
    [queue.cache removeAllObjects];
}

- (GYDataContextQueue *)queueForDBName:(NSString *)dbName {
    if (!dbName.length) {
        NSAssert(NO, @"db name cannot be nil");
        return nil;
    }
    
    @synchronized(self.dataCenterQueues) {
        GYDataContextQueue *queue = [self.dataCenterQueues objectForKey:dbName];
        if (!queue) {
            queue = [[GYDataContextQueue alloc] initWithDBName:dbName];
            [self.dataCenterQueues setObject:queue forKey:dbName];
        }
        return queue;
    }
}

- (NSMutableDictionary *)tableCacheFromDBCache:(NSMutableDictionary *)cache
                                         class:(Class<GYModelObjectProtocol>)modelClass {
    if ([modelClass cacheLevel] == GYCacheLevelNoCache) {
        return nil;
    }
    if (![modelClass primaryKey]) {
        return nil;
    }
    
    // Key by class name, not table name: two classes can map to the same table
    // (different property subsets), and they must not share instances.
    NSString *cacheKey = NSStringFromClass(modelClass);
    NSMutableDictionary *tableCache = [cache objectForKey:cacheKey];
    if (!tableCache) {
        tableCache = [[NSMutableDictionary alloc] init];
        [cache setObject:tableCache forKey:cacheKey];
    }
    return tableCache;
}

- (NSString *)whereIdSqlForClass:(Class<GYModelObjectProtocol>)modelClass {
    NSAssert([modelClass primaryKey], @"modelClass must have primary key");
    static const void * const kWhereIdSqlKey = &kWhereIdSqlKey;
    NSString *sql = objc_getAssociatedObject(modelClass, kWhereIdSqlKey);
    if (!sql) {
        sql = [[NSString alloc] initWithFormat:@"WHERE %@=?", [GYDCUtilities columnForClass:modelClass property:[modelClass primaryKey]]];
        objc_setAssociatedObject(modelClass, kWhereIdSqlKey, sql, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return sql;
}

@end
