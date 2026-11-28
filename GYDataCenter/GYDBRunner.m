//
//  GYDBRunner.m
//  GYDBRunner
//
//  Created by 佘泽坡 on 6/24/16.
//  Copyright © 2016 佘泽坡. All rights reserved.
//

#if !defined(__has_feature) || !__has_feature(objc_arc)
#error "This file requires ARC support."
#endif

#import "GYDBRunner.h"
#import <FMDB/FMDB.h>
#import "GYDCUtilities.h"
#import "GYModelObjectProtocol.h"
#import "GYReflection.h"
#import <objc/runtime.h>
#import <UIKit/UIKit.h>

// Writes are wrapped in a long-lived transaction that is committed once per
// interval. This is a performance trade-off: if the process crashes or is
// killed, up to kTransactionTimeInterval seconds of writes are lost. Call
// -synchronizeDB: / -synchronizeAllData (or use -inTransaction:) when
// durability matters.
static const BOOL kAutoTransaction = YES;
static const double kTransactionTimeInterval = 1;

@interface GYDatabaseInfo : NSObject

@property (nonatomic, copy) NSString *dbName;
@property (nonatomic, strong) FMDatabaseQueue *databaseQueue;
@property (nonatomic, strong) NSMutableSet *updatedTables;
// Atomic: created under the _databaseInfos lock, read from the database queue.
@property (atomic, strong) dispatch_source_t timer;
@property (nonatomic, strong) dispatch_queue_t commitQueue;
// YES while the timer is dispatch_suspend'ed. A suspended dispatch source must
// be resumed before it is released, so the cancel path checks this.
@property (nonatomic, assign) BOOL timerSuspended;
@property (nonatomic, assign) BOOL needCommitTransaction;
@property (nonatomic, assign) BOOL inExplicitTransaction;
// The connection is closed by -synchronizeDB:. The next use opens a fresh
// FMDatabase, which needs shouldCacheStatements set again.
@property (nonatomic, assign) BOOL needsStatementCacheSetup;
// Nesting depth of explicit transactions. SQLite has no nested transactions,
// so only the outermost begin/commit touches the database.
@property (nonatomic, assign) NSInteger transactionDepth;
// Set when a nested transaction rolls back; the outermost commit then rolls
// back the whole transaction instead of committing it.
@property (nonatomic, assign) BOOL needsRollback;
@property (nonatomic, assign) NSInteger writeCount;

@end

@implementation GYDatabaseInfo

- (instancetype)init {
    if (self = [super init]) {
        _updatedTables = [[NSMutableSet alloc] init];
    }
    return self;
}

@end

@interface GYDBRunner ()

@property (nonatomic, strong) NSMutableDictionary *databaseInfos;
@property (nonatomic, strong) NSMutableDictionary *writeCounts;

@end

@implementation GYDBRunner

#pragma mark - Initialization

+ (GYDBRunner *)sharedInstanceWithCacheDelegate:(id<GYDBCache>)delegate {
    static GYDBRunner *sharedInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedInstance = [[GYDBRunner alloc] initWithCacheDelegate:delegate];
        NSData *data = [NSData dataWithContentsOfFile:[self pathForAnalyzeStatistics]];
        if (data.length) {
            sharedInstance.writeCounts = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainers format:nil error:nil];
        } else {
            sharedInstance.writeCounts = [[NSMutableDictionary alloc] init];
        }
    });
    
    sharedInstance.cacheDelegate = delegate;
    
    return sharedInstance;
}

- (id)initWithCacheDelegate:(id<GYDBCache>)delegate {
    if (self = [super init]) {
        _cacheDelegate = delegate;
        _databaseInfos = [[NSMutableDictionary alloc] init];
    }
    return self;
}

#pragma mark - Data Manipulation

- (NSArray *)objectsOfClass:(Class<GYModelObjectProtocol>)modelClass
                 properties:(NSArray *)properties
                      where:(NSString *)where
                  arguments:(NSArray *)arguments {
    NSMutableArray *objects = [[NSMutableArray alloc] init];
    
    if ([modelClass fts] && [modelClass primaryKey] && !properties.count) {
        properties = [GYDCUtilities persistentPropertiesForClass:modelClass];
    }
    // Always select the mapped columns explicitly. With "SELECT *", a column
    // left over from a property removed from the model would shift every
    // following column onto the wrong property.
    NSString *columnSql = [self columnSqlForClass:modelClass properties:properties withPrefix:NO];
    NSMutableString *sql = [[NSMutableString alloc] initWithFormat:@"SELECT %@ FROM %@", columnSql, [modelClass tableName]];
    if (where) {
        [sql appendFormat:@" %@", where];
    }
    NSUInteger length = properties.count;
    if (!length) {
        length = [GYDCUtilities persistentPropertiesForClass:modelClass].count;
    }
    NSMutableArray *indexedProperties = [[NSMutableArray alloc] initWithCapacity:length];
    BOOL loadsAllProperties = [self class:modelClass loadsAllProperties:properties];

    GYDatabaseInfo *databaseInfo = [self databaseInfoForClass:modelClass];
    [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
        FMResultSet *resultSet = [db executeQuery:sql withArgumentsInArray:arguments];
        while ([resultSet next]) {
            id object = [self objectOfClass:modelClass
                                  resultSet:resultSet
                                      range:NSMakeRange(0, length)
                                 properties:indexedProperties
                         loadsAllProperties:loadsAllProperties];
            [objects addObject:object];
        }
    }];
    
    return objects;
}

- (BOOL)class:(Class<GYModelObjectProtocol>)modelClass
loadsAllProperties:(NSArray *)properties {
    // An empty array means the same as nil everywhere else in this class: the
    // query selects all persistent properties.
    if (!properties.count) {
        return YES;
    }
    NSArray *allProperties = [GYDCUtilities persistentPropertiesForClass:modelClass];
    return [[NSSet setWithArray:properties] isEqualToSet:[NSSet setWithArray:allProperties]];
}

- (NSArray *)objectsOfClass:(Class<GYModelObjectProtocol>)leftClass
                 properties:(NSArray *)leftProperties
                 rightClass:(Class<GYModelObjectProtocol>)rightClass
                 properties:(NSArray *)rightProperties
                   joinType:(GYSQLJoinType)joinType
              joinCondition:(NSString *)joinCondition
                      where:(NSString *)where
                  arguments:(NSArray *)arguments {
    if (![[leftClass dbName] isEqualToString:[rightClass dbName]]) {
        // Joining tables from different database connections would silently
        // query the right table from the left database.
        NSLog(@"DB Error: Tables in a join must come from the same database ('%@' vs '%@').",
              [leftClass dbName], [rightClass dbName]);
        NSAssert(NO, @"Tables in join sql should come from the same db");
        return @[ @[], @[] ];
    }

    // Explicit columns for the same reason as the non-join query: "SELECT *"
    // would misalign the column-to-property mapping when the table has a
    // leftover column that no longer maps to a property.
    NSString *leftColumnSql = [self columnSqlForClass:leftClass properties:leftProperties withPrefix:YES];
    NSString *rightColumnSql = [self columnSqlForClass:rightClass properties:rightProperties withPrefix:YES];
    NSString *columnSql = [[NSString alloc] initWithFormat:@"%@,%@", leftColumnSql, rightColumnSql];
    
    NSString *join = @"INNER JOIN";
    switch (joinType) {
        case GYSQLJoinTypeInner:
            break;
        case GYSQLJoinTypeLeft:
            join = @"LEFT OUTER JOIN";
            break;
        case GYSQLJoinTypeCross:
            NSAssert(joinCondition.length == 0, @"Cross join cannot have join condition");
            join = @"CROSS JOIN";
            break;
        default:
            NSAssert(NO, @"Invalid join type");
            break;
    }
    
    // SQLite allows JOIN without a constraint (it behaves like a cross join).
    // A CROSS JOIN must not have one. Only append "ON" when a condition exists,
    // otherwise "%@" with a nil condition would produce the invalid "ON (null)".
    NSMutableString *sql = [[NSMutableString alloc] initWithFormat:@"SELECT %@ FROM %@ %@ %@", columnSql, [leftClass tableName], join, [rightClass tableName]];
    if (joinCondition.length) {
        [sql appendFormat:@" ON %@", joinCondition];
    }
    if (where) {
        [sql appendFormat:@" %@", where];
    }
    
    NSMutableArray *leftObjects = [[NSMutableArray alloc] init];
    NSMutableArray *rightObjects = [[NSMutableArray alloc] init];
    NSUInteger leftLength = leftProperties.count;
    if (!leftLength) {
        leftLength = [GYDCUtilities persistentPropertiesForClass:leftClass].count;
    }
    NSMutableArray *leftIndexedProperties = [[NSMutableArray alloc] initWithCapacity:leftLength];
    NSUInteger rightLength = rightProperties.count;
    if (!rightLength) {
        rightLength = [GYDCUtilities persistentPropertiesForClass:rightClass].count;
    }
    NSMutableArray *rightIndexedProperties = [[NSMutableArray alloc] initWithCapacity:rightLength];
    BOOL leftLoadsAllProperties = [self class:leftClass loadsAllProperties:leftProperties];
    BOOL rightLoadsAllProperties = [self class:rightClass loadsAllProperties:rightProperties];

    GYDatabaseInfo *databaseInfo = [self databaseInfoForClass:leftClass];
    [self databaseInfoForClass:rightClass];
    [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
        FMResultSet *resultSet = [db executeQuery:sql withArgumentsInArray:arguments];
        while ([resultSet next]) {
            [leftObjects addObject:[self objectOfClass:leftClass
                                             resultSet:resultSet
                                                 range:NSMakeRange(0, leftLength)
                                            properties:leftIndexedProperties
                                    loadsAllProperties:leftLoadsAllProperties]];
            [rightObjects addObject:[self objectOfClass:rightClass
                                              resultSet:resultSet
                                                  range:NSMakeRange(leftLength, rightLength)
                                             properties:rightIndexedProperties
                                     loadsAllProperties:rightLoadsAllProperties]];
        }
    }];
    
    return @[leftObjects, rightObjects];
}

- (NSString *)columnSqlForClass:(Class<GYModelObjectProtocol>)modelClass
                     properties:(NSArray *)properties
                     withPrefix:(BOOL)withPrefix {
    if (!properties.count) {
        properties = [GYDCUtilities persistentPropertiesForClass:modelClass];
    }

    // -objectOfClass: recognizes the primary key by its position in the result
    // set (index 0 of the range), so the primary key must always be selected
    // first. Do not rely on the order the model declares its properties in.
    NSString *primaryKey = [modelClass primaryKey];
    if (primaryKey &&
        [properties containsObject:primaryKey] &&
        ![[properties firstObject] isEqualToString:primaryKey]) {
        NSMutableArray *orderedProperties = [properties mutableCopy];
        [orderedProperties removeObject:primaryKey];
        [orderedProperties insertObject:primaryKey atIndex:0];
        properties = orderedProperties;
    }

    NSMutableString *columnSql = [[NSMutableString alloc] init];
    NSString *tableName = [modelClass tableName];
    for (NSUInteger i = 0; i < [properties count]; ++i) {
        NSString *property = [properties objectAtIndex:i];
        NSAssert([[GYDCUtilities persistentPropertiesForClass:modelClass] containsObject:property], @"Property %@ is not persistent", property);
        NSString *column = [GYDCUtilities columnForClass:modelClass property:property];
        if (i) {
            if (withPrefix) {
                [columnSql appendFormat:@",%@.%@", tableName, column];
            } else {
                [columnSql appendFormat:@",%@", column];
            }
        } else {
            if (withPrefix) {
                [columnSql appendFormat:@"%@.%@", tableName, column];
            } else {
                [columnSql appendFormat:@"%@", column];
            }
        }
    }
    
    return columnSql;
}

- (id)objectOfClass:(Class<GYModelObjectProtocol>)modelClass
          resultSet:(FMResultSet *)resultSet
              range:(NSRange)range
         properties:(NSMutableArray *)properties
 loadsAllProperties:(BOOL)loadsAllProperties {
    id object = nil;
    for (NSInteger i = range.location; i < range.location + range.length; ++i) {
        NSInteger index = i - range.location;
        if (index >= properties.count) {
            NSString *column = [resultSet columnNameForIndex:(int)i];
            [properties addObject:[GYDCUtilities propertyForClass:modelClass column:column]];
        }
        NSString *property = [properties objectAtIndex:index];

        if (index == 0 && [property isEqualToString:[modelClass primaryKey]]) {
            id value = [self valueForClass:modelClass property:property resultSet:resultSet index:(int)i];
            if (value) {
                id<GYModelObjectProtocol> cache = [_cacheDelegate objectOfClass:modelClass id:value];
                if (cache && !cache.isFault) {
                    return cache;
                }
                if (!cache) {
                    object = [[(Class)modelClass alloc] init];
                    [object setValue:value forKey:property];
                } else {
                    object = cache;
                    // Only a query that loads every persistent property can
                    // turn a fault into a fully realized object.
                    if (loadsAllProperties) {
                        [object setValue:@NO forKey:@"fault"];
                    }
                }
            } else {
                // A NULL primary key means this row does not exist (the absent
                // side of a LEFT JOIN). Keep a placeholder so the two sides of
                // the join result stay aligned, and mark it as a fault so that
                // it can never be saved.
                object = [[(Class)modelClass alloc] init];
                [object setValue:@YES forKey:@"fault"];
            }
        } else {
            if (!object) {
                object = [[(Class)modelClass alloc] init];
            }
            [self setProperty:property
                     ofObject:object
                withResultSet:resultSet
                        index:(int)i];
        }
    }
    if (object && !loadsAllProperties) {
        // A partially loaded object must never be treated as complete,
        // otherwise saving it would overwrite the unloaded columns with NULL.
        [object setValue:@YES forKey:@"fault"];
    }
    return object;
}

- (void)setProperty:(NSString *)property
           ofObject:(id)modelObject
      withResultSet:(FMResultSet *)resultSet
              index:(int)index {
    id value = [self valueForClass:[modelObject class]
                          property:property
                         resultSet:resultSet
                             index:index];
    if (value) {
        [modelObject setValue:value forKey:property];
    }
}

- (id)valueForClass:(Class<GYModelObjectProtocol>)modelClass
           property:(NSString *)property
          resultSet:(FMResultSet *)resultSet
              index:(int)index {
    GYPropertyType propertyType = [[[modelClass propertyTypes] objectForKey:property] unsignedIntegerValue];
    Class propertyClass;
    if (propertyType == GYPropertyTypeRelationship) {
        propertyClass = [[modelClass propertyClasses] objectForKey:property];
        propertyType = [[[propertyClass propertyTypes] objectForKey:[propertyClass primaryKey]] unsignedIntegerValue];
    }
    
    id value = nil;
    if (![self needSerializationForType:propertyType]) {
        if (propertyType == GYPropertyTypeDate) {
            value = [resultSet dateForColumnIndex:index];
        } else {
            value = [resultSet objectForColumnIndex:index];
        }
    } else {
        NSData *data = [resultSet dataForColumnIndex:index];
        if (data.length) {
            if (propertyType == GYPropertyTypeTransformable) {
                Class propertyClass = [[modelClass propertyClasses] objectForKey:property];
                value = [propertyClass reverseTransformedValue:data];
            } else {
                value = [self valueAfterDecodingData:data];
            }
            if (!value) {
                NSAssert(NO, @"database=%@, table=%@, property=%@", [modelClass dbName], [modelClass tableName], property);
            }
        }
    }
    if ([value isKindOfClass:[NSNull class]]) {
        value = nil;
    }
    
    if (propertyClass && value) {
        id cache = [_cacheDelegate objectOfClass:propertyClass id:value];
        if (!cache) {
            cache = [[(Class)propertyClass alloc] init];
            [cache setValue:value forKey:[propertyClass primaryKey]];
            [cache setValue:@YES forKey:@"fault"];
            [_cacheDelegate cacheObject:cache];
        }
        value = cache;
    }
    return value;
}

- (BOOL)needSerializationForType:(GYPropertyType)type {
    if ([self mapsIntegerForType:type] ||
        [self mapsRealForType:type] ||
        [self mapsTextForType:type] ||
        type == GYPropertyTypeData ||
        type == GYPropertyTypeRelationship) {
        return NO;
    } else {
        return YES;
    }
}

- (id)valueAfterDecodingData:(NSData *)data {
    // Must match -dataAfterEncodingObject:, which writes non-secure archives.
    NSError *error = nil;
    NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:&error];
    if (!unarchiver) {
        NSLog(@"DB Error: Failed to read archived data: %@", error);
        return nil;
    }
    unarchiver.requiresSecureCoding = NO;
    id value = nil;
    @try {
        value = [unarchiver decodeObjectForKey:NSKeyedArchiveRootObjectKey];
    } @catch (NSException *exception) {
        NSLog(@"DB Error: Failed to decode archived data: %@", exception);
        value = nil;
    }
    [unarchiver finishDecoding];
    return value;
}

- (NSArray *)idsOfClass:(Class<GYModelObjectProtocol>)modelClass
                  where:(NSString *)where
              arguments:(NSArray *)arguments {
    if (![modelClass primaryKey]) {
        return nil;
    }
    
    NSMutableArray *ids = [[NSMutableArray alloc] init];
    
    NSString *primaryKeyColumn = [GYDCUtilities columnForClass:modelClass property:[modelClass primaryKey]];
    NSMutableString *sql = [[NSMutableString alloc] initWithFormat:@"SELECT %@ FROM %@", primaryKeyColumn, [modelClass tableName]];
    if (where) {
        [sql appendFormat:@" %@", where];
    }
    
    GYDatabaseInfo *databaseInfo = [self databaseInfoForClass:modelClass];
    [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
        FMResultSet *resultSet = [db executeQuery:sql withArgumentsInArray:arguments];
        while ([resultSet next]) {
            id objectId = [resultSet objectForColumnName:primaryKeyColumn];
            [ids addObject:objectId];
        }
    }];
    
    return ids;
}

- (NSNumber *)aggregateOfClass:(Class<GYModelObjectProtocol>)modelClass
                      function:(NSString *)function
                         where:(NSString *)where
                     arguments:(NSArray *)arguments {
    __block NSNumber *result = nil;
    
    NSMutableString *sql = [[NSMutableString alloc] initWithFormat:@"SELECT %@ FROM %@", function, [modelClass tableName]];
    if (where) {
        [sql appendFormat:@" %@", where];
    }
    
    GYDatabaseInfo *databaseInfo = [self databaseInfoForClass:modelClass];
    [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
        FMResultSet *resultSet = [db executeQuery:sql withArgumentsInArray:arguments];
        if ([resultSet next]) {
            result = [resultSet objectForColumnIndex:0];
        }
        [resultSet close];
    }];
    if (![result isKindOfClass:[NSNull class]]) {
        return result;
    }
    return nil;
}

- (BOOL)saveObject:(id<GYModelObjectProtocol>)object {
    if (!object) {
        NSAssert(NO, @"object cannot be nil");
        return NO;
    }
    if (object.isFault) {
        // A fault/partially loaded object does not know the values of the
        // columns it never loaded. Saving it would write NULL over them.
        NSLog(@"DB Error: Refusing to save fault object of class %@. Load all of its properties first.",
              NSStringFromClass([object class]));
        NSAssert(NO, @"Cannot save a fault object.");
        return NO;
    }

    Class<GYModelObjectProtocol> modelClass = [object class];
    BOOL hasPrimaryKey = [self isPrimaryKeyProvidedWithObject:object];
    
    NSString *sql = nil;
    NSArray *properties = nil;
    [self getSql:&sql properties:&properties forClass:modelClass withPrimaryKey:hasPrimaryKey];
    
    NSMutableArray *arguments = [[NSMutableArray alloc] initWithCapacity:properties.count];
    for (NSString *property in properties) {
        [arguments addObject:[self valueOfProperty:property ofObject:object]];
    }
    
    __block BOOL success = NO;
    GYDatabaseInfo *databaseInfo = [self databaseInfoForClass:modelClass];
    if (!hasPrimaryKey) {
        [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
            success = [self executeUpdate:sql
                     withArgumentsInArray:arguments
                              inDatabase:db
                                 context:@"Insert object"];
            if (success) {
                [self recordWriteOperationForDatabaseInfo:databaseInfo];
                [(id)object setValue:@([db lastInsertRowId]) forKey:[modelClass primaryKey]];
            }
        }];
    } else {
        [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
            success = [self executeUpdate:sql
                     withArgumentsInArray:arguments
                              inDatabase:db
                                 context:@"Save object"];
            if (success) {
                [self recordWriteOperationForDatabaseInfo:databaseInfo];
            }
        }];
    }
    return success;
}

- (void)getSql:(NSString **)sql properties:(NSArray **)properties forClass:(Class<GYModelObjectProtocol>)modelClass withPrimaryKey:(BOOL)hasPrimaryKey {
    NSMutableArray *tempProperties = [[GYDCUtilities persistentPropertiesForClass:modelClass] mutableCopy];
    if (!hasPrimaryKey && [modelClass primaryKey]) {
        [tempProperties removeObject:[modelClass primaryKey]];
    }
    *properties = tempProperties;
    
    static const void * const kSaveSqlKey = &kSaveSqlKey;
    static const void * const kSaveSqlForAutoIncreamentKey = &kSaveSqlForAutoIncreamentKey;
    if (hasPrimaryKey) {
        *sql = objc_getAssociatedObject(modelClass, kSaveSqlKey);
    } else {
        *sql = objc_getAssociatedObject(modelClass, kSaveSqlForAutoIncreamentKey);
    }
    
    if (!*sql) {
        NSMutableArray *columns = [[NSMutableArray alloc] init];
        NSMutableArray *questionMarks = [[NSMutableArray alloc] init];
        for (NSString *property in *properties) {
            [columns addObject:[GYDCUtilities columnForClass:modelClass property:property]];
            [questionMarks addObject:@"?"];
        }
        
        *sql = [NSString stringWithFormat:@"REPLACE INTO %@ (%@) VALUES (%@)",
                [modelClass tableName],
                [columns componentsJoinedByString:@","],
                [questionMarks componentsJoinedByString:@","]];
        
        if (hasPrimaryKey) {
            objc_setAssociatedObject(modelClass, kSaveSqlKey, *sql, OBJC_ASSOCIATION_COPY_NONATOMIC);
        } else {
            objc_setAssociatedObject(modelClass, kSaveSqlForAutoIncreamentKey, *sql, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
    }
}

- (BOOL)isPrimaryKeyProvidedWithObject:(id<GYModelObjectProtocol>)object {
    NSString *primaryKey = [[object class] primaryKey];
    if (!primaryKey) {
        return YES;
    }
    
    id value = [(id)object valueForKey:primaryKey];
    GYPropertyType propertyType = [[[[object class] propertyTypes] objectForKey:primaryKey] unsignedIntegerValue];
    if ([self mapsIntegerForType:propertyType]) {
        if (!value) {
            return NO;
        }
        if (![value isKindOfClass:[NSNumber class]]) {
            // A non-number value cannot be compared with zero; treat it as an
            // explicit (provided) key instead of crashing on the cast below.
            NSLog(@"DB Warning: The primary key '%@' of class %@ is not an NSNumber (got %@). Treating it as provided.",
                  primaryKey, NSStringFromClass([object class]), NSStringFromClass([value class]));
            return YES;
        }
        if ([((NSNumber *)value) isEqualToNumber:@(0)]) {
            return NO;
        } else {
            return YES;
        }
    } else {
        if (!value) {
            // Auto increment only exists for integer keys. A nil string/date
            // key cannot be generated, so the row will fail its constraint.
            NSLog(@"DB Error: The primary key '%@' of class %@ is not an integer and has no value. Auto increment is supported for integer types only.",
                  primaryKey, NSStringFromClass([object class]));
        }
        return YES;
    }
}

- (id)valueOfProperty:(NSString *)property ofObject:(id)modelObject {
    Class modelClass = [modelObject class];
    GYPropertyType propertyType = [[[modelClass propertyTypes] objectForKey:property] unsignedIntegerValue];
    
    id value = nil;
    if (propertyType == GYPropertyTypeRelationship) {
        value = [modelObject valueForKey:property];
        if (value) {
            Class propertyClass = [[modelClass propertyClasses] objectForKey:property];
            value = [value valueForKey:[propertyClass primaryKey]];
        }
    } else if (![self needSerializationForType:propertyType]) {
        value = [modelObject valueForKey:property];
    } else {
        id propertyValue = [modelObject valueForKey:property];
        if (propertyValue) {
            if (propertyType == GYPropertyTypeTransformable) {
                Class propertyClass = [[modelClass propertyClasses] objectForKey:property];
                value = [propertyClass transformedValue:propertyValue];
            } else if ([propertyValue conformsToProtocol:@protocol(NSCoding)]) {
                value = [self dataAfterEncodingObject:propertyValue];
            } else {
                NSAssert(0, @"DB Error: Don't know how to store property '%@'.", property);
            }
        }
    }
    
    if (!value) {
        value = [NSNull null];
    }
    
    return value;
}

- (NSData *)dataAfterEncodingObject:(id<NSCoding>)object {
    // Archive without requiring secure coding: classes that implement NSCoding
    // but not NSSecureCoding used to fail here, and the failure was silently
    // stored as NULL. Decoding uses the same (non-secure) mode. The database is
    // assumed to live inside the app sandbox and to be trusted; if a database
    // from an untrusted source can ever be opened, use NSSecureCoding with an
    // explicit class allowlist instead.
    NSKeyedArchiver *archiver = [[NSKeyedArchiver alloc] initRequiringSecureCoding:NO];
    BOOL failed = NO;
    @try {
        [archiver encodeObject:object forKey:NSKeyedArchiveRootObjectKey];
    } @catch (NSException *exception) {
        NSLog(@"DB Error: Failed to archive object of class %@: %@",
              NSStringFromClass([(id)object class]), exception);
        failed = YES;
    }
    // finishEncoding must run on every path: releasing an unfinalized
    // NSKeyedArchiver raises from dealloc, which would turn a recoverable
    // encoding failure into a crash while the exception unwinds.
    @try {
        [archiver finishEncoding];
    } @catch (NSException *exception) {
        NSLog(@"DB Error: Failed to finish archiving object of class %@: %@",
              NSStringFromClass([(id)object class]), exception);
        failed = YES;
    }
    return failed ? nil : archiver.encodedData;
}

- (void)deleteClass:(Class<GYModelObjectProtocol>)modelClass
              where:(NSString *)where
          arguments:(NSArray *)arguments {
    NSString *sql = nil;
    if (where) {
        sql = [NSString stringWithFormat:@"DELETE FROM %@ %@", [modelClass tableName], where];
    } else {
        sql = [NSString stringWithFormat:@"DELETE FROM %@", [modelClass tableName]];
    }
    
    GYDatabaseInfo *databaseInfo = [self databaseInfoForClass:modelClass];
    [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
        BOOL success = [self executeUpdate:sql
                       withArgumentsInArray:arguments
                                inDatabase:db
                                   context:@"Delete objects"];
        if (success) {
            [self recordWriteOperationForDatabaseInfo:databaseInfo];
        }
    }];
}

- (NSInteger)updateClass:(Class<GYModelObjectProtocol>)modelClass
                     set:(NSDictionary *)set
                   where:(NSString *)where
               arguments:(NSArray *)arguments {
    if (!set.count) {
        // An empty set would build "UPDATE table SET" and fail in SQLite with a
        // syntax error that says nothing about the caller's mistake.
        NSLog(@"DB Error: Argument 'set' should not be empty.");
        NSAssert(NO, @"DB Error: Argument 'set' should not be empty.");
        return -1;
    }

    NSMutableDictionary *effectiveSet = [set mutableCopy];
    NSString *primaryKey = [modelClass primaryKey];
    if (primaryKey && [effectiveSet objectForKey:primaryKey]) {
        // Changing the primary key would leave the cache keyed by the old value
        // and can create a second instance for the same row. Strip it instead
        // of failing: callers often pass whole model dictionaries.
        NSLog(@"DB Warning: The primary key '%@' of class %@ cannot be updated. Ignoring it.",
              primaryKey, NSStringFromClass(modelClass));
        [effectiveSet removeObjectForKey:primaryKey];
        if (!effectiveSet.count) {
            // Nothing left to update. Report it as a failed update rather than
            // as "no row matched", so the caller does not drop its cache entry.
            return -1;
        }
    }

    NSMutableString *setSql = [[NSMutableString alloc] initWithString:@"SET "];
    NSMutableArray *values = [[NSMutableArray alloc] init];
    id<GYModelObjectProtocol> modelObject = [[(Class)modelClass alloc] init];
    NSArray *allKeys = effectiveSet.allKeys;
    NSUInteger count = [allKeys count];
    for (NSUInteger i = 0; i < count; ++i) {
        if (i) {
            [setSql appendString:@","];
        }
        NSString *key = [allKeys objectAtIndex:i];
        id value = [effectiveSet objectForKey:key];
        [setSql appendFormat:@"%@=?", [GYDCUtilities columnForClass:modelClass property:key]];
        if (value == [NSNull null]) {
            GYPropertyType propertyType = [[[modelClass propertyTypes] objectForKey:key] unsignedIntegerValue];
            if ([GYDCUtilities isScalarPropertyType:propertyType]) {
                // A scalar property cannot be set to nil through KVC. Bind SQL
                // NULL and leave the throwaway object's default (zero) alone.
                [values addObject:[NSNull null]];
                continue;
            }
            value = nil;
        }
        [(id)modelObject setValue:value forKey:key];
        [values addObject:[self valueOfProperty:key ofObject:modelObject]];
    }
    
    NSMutableString *sql = [[NSMutableString alloc] initWithFormat:@"UPDATE %@ %@", [modelClass tableName], setSql];
    if (where) {
        [sql appendFormat:@" %@", where];
    }
    [values addObjectsFromArray:arguments];
    
    __block NSInteger affectedRows = -1;
    GYDatabaseInfo *databaseInfo = [self databaseInfoForClass:modelClass];
    [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
        BOOL success = [self executeUpdate:sql
                       withArgumentsInArray:values
                                inDatabase:db
                                   context:@"Update objects"];
        if (success) {
            [self recordWriteOperationForDatabaseInfo:databaseInfo];
            affectedRows = (NSInteger)[db changes];
        }
    }];
    return affectedRows;
}

- (void)recordWriteOperationForDatabaseInfo:(GYDatabaseInfo *)databaseInfo {
    if (databaseInfo.timer) {
        databaseInfo.needCommitTransaction = YES;
    }
    ++databaseInfo.writeCount;
}

- (BOOL)executeUpdate:(NSString *)sql
   withArgumentsInArray:(NSArray *)arguments
           inDatabase:(FMDatabase *)db
              context:(NSString *)context {
    BOOL success = [db executeUpdate:sql withArgumentsInArray:arguments];
    if (!success) {
        NSLog(@"DB Error: %@ failed (SQL: %@), error: %@",
              context, sql, [db lastErrorMessage]);
    }
    return success;
}

- (void)beginTransactionForDbName:(NSString *)dbName {
    GYDatabaseInfo *databaseInfo = [self databaseInfoForDbName:dbName];
    [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
        if (databaseInfo.transactionDepth > 0) {
            // SQLite has no nested transactions. Keep the outer transaction
            // open and only count the nesting, so an inner commit cannot
            // commit (or an inner begin cannot split) the outer transaction.
            ++databaseInfo.transactionDepth;
            return;
        }

        databaseInfo.transactionDepth = 1;
        databaseInfo.inExplicitTransaction = YES;
        databaseInfo.needsRollback = NO;
        if (databaseInfo.timer) {
            dispatch_suspend(databaseInfo.timer);
            databaseInfo.timerSuspended = YES;
            [db commit];
            databaseInfo.needCommitTransaction = NO;
        }

        [db beginTransaction];
    }];
}

- (BOOL)commitTransactionForDbName:(NSString *)dbName {
    __block BOOL rolledBack = NO;
    GYDatabaseInfo *databaseInfo = [self databaseInfoForDbName:dbName];
    [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
        if (databaseInfo.transactionDepth == 0) {
            NSLog(@"DB Log: Ignoring unbalanced commit on database '%@'.", dbName);
            return;
        }
        if (databaseInfo.transactionDepth > 1) {
            --databaseInfo.transactionDepth;
            return;
        }

        databaseInfo.transactionDepth = 0;
        databaseInfo.inExplicitTransaction = NO;
        databaseInfo.needCommitTransaction = NO;

        if (databaseInfo.needsRollback) {
            // A nested block failed but the outer block caught the exception
            // and tried to commit; the whole transaction must be discarded.
            NSLog(@"DB Log: Rolling back transaction on database '%@' because a nested block failed.", dbName);
            [db rollback];
            rolledBack = YES;
        } else {
            [db commit];
        }
        databaseInfo.needsRollback = NO;

        if (databaseInfo.timer) {
            [db beginTransaction];
            dispatch_resume(databaseInfo.timer);
            databaseInfo.timerSuspended = NO;
        }
    }];
    return rolledBack;
}

- (void)rollbackTransactionForDbName:(NSString *)dbName {
    GYDatabaseInfo *databaseInfo = [self databaseInfoForDbName:dbName];
    [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
        if (databaseInfo.transactionDepth == 0) {
            NSLog(@"DB Log: Ignoring unbalanced rollback on database '%@'.", dbName);
            return;
        }
        if (databaseInfo.transactionDepth > 1) {
            // No savepoints: the inner part cannot be undone on its own, so
            // flag the whole transaction for rollback by the outermost block.
            --databaseInfo.transactionDepth;
            databaseInfo.needsRollback = YES;
            return;
        }

        databaseInfo.transactionDepth = 0;
        databaseInfo.inExplicitTransaction = NO;
        databaseInfo.needsRollback = NO;
        databaseInfo.needCommitTransaction = NO;

        [db rollback];

        if (databaseInfo.timer) {
            [db beginTransaction];
            dispatch_resume(databaseInfo.timer);
            databaseInfo.timerSuspended = NO;
        }
    }];
}

- (void)vacuumAllDBs {
    NSArray *databaseInfos;
    @synchronized(_databaseInfos) {
        databaseInfos = _databaseInfos.allValues;
    }
    for (GYDatabaseInfo *databaseInfo in databaseInfos) {
        [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
            if (databaseInfo.transactionDepth > 0) {
                // VACUUM cannot run inside a transaction, and committing here
                // would break the atomicity of a user's inTransaction: block.
                NSLog(@"DB Log: Skipping VACUUM on database '%@' because a transaction is open.",
                      databaseInfo.dbName);
                return;
            }
            if (databaseInfo.timer) {
                dispatch_suspend(databaseInfo.timer);
                databaseInfo.timerSuspended = YES;
                [db commit];
                databaseInfo.needCommitTransaction = NO;
            }
            BOOL success = [db executeStatements:@"VACUUM"];
            if (!success) {
                NSLog(@"DB Error: VACUUM failed on database '%@': %@",
                      databaseInfo.dbName, [db lastErrorMessage]);
            }
            if (databaseInfo.timer) {
                [db beginTransaction];
                dispatch_resume(databaseInfo.timer);
            }
        }];
    }
}

- (BOOL)synchronizeDB:(NSString *)dbName {
    GYDatabaseInfo *databaseInfo = nil;
    @synchronized(_databaseInfos) {
        databaseInfo = [_databaseInfos objectForKey:dbName];
    }
    if (!databaseInfo) {
        return YES;
    }

    // Do the I/O without holding _databaseInfos: committing a large transaction
    // or running ANALYZE can take a while and would block every other database.
    __block BOOL synchronized = YES;
    [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
        if (databaseInfo.transactionDepth > 0) {
            // Reentrant call from inside an inTransaction: block (e.g. a
            // background notification posted on the same thread). Committing
            // here would break the transaction's atomicity, so leave both
            // the database and its timer untouched.
            NSLog(@"DB Log: Deferring synchronization of database '%@' because a transaction is open.",
                  dbName);
            synchronized = NO;
            return;
        }
        if (databaseInfo.timer) {
            if (databaseInfo.timerSuspended) {
                // A suspended dispatch source must be resumed before it is
                // released, otherwise it leaks.
                dispatch_resume(databaseInfo.timer);
                databaseInfo.timerSuspended = NO;
            }
            dispatch_source_cancel(databaseInfo.timer);
            databaseInfo.timer = nil;
            [db commit];
        }
        if (databaseInfo.writeCount >= 500) {
            if (![db executeStatements:@"ANALYZE"]) {
                NSLog(@"DB Error: ANALYZE failed on database '%@': %@",
                      dbName, [db lastErrorMessage]);
            }
            databaseInfo.writeCount = 0;
        }
    }];
    if (!synchronized) {
        return NO;
    }

    // Do not hold _databaseInfos across the commit above, but do hold it while
    // closing: -databaseInfoForDbName: recreates the auto transaction under the
    // same lock, so a transaction cannot start between this check and the close
    // (SQLite would roll an open transaction back when the connection closes,
    // silently discarding a write that has already returned success).
    @synchronized(_databaseInfos) {
        if (databaseInfo.timer || databaseInfo.transactionDepth > 0 ||
            databaseInfo.inExplicitTransaction) {
            NSLog(@"DB Log: Skipping close of database '%@' because it was used again during synchronization.",
                  dbName);
            return NO;
        }
        @synchronized(databaseInfo.updatedTables) {
            [databaseInfo.databaseQueue close];
            [databaseInfo.updatedTables removeAllObjects];
        }
    }
    // The next inDatabase: opens a fresh FMDatabase, so statement caching has
    // to be enabled again on that connection.
    databaseInfo.needsStatementCacheSetup = YES;

    NSDictionary *writeCounts = nil;
    @synchronized(_databaseInfos) {
        [self.writeCounts setObject:@(databaseInfo.writeCount) forKey:dbName];
        writeCounts = [self.writeCounts copy];
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:writeCounts
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    [data writeToFile:[GYDBRunner pathForAnalyzeStatistics] atomically:YES];
    return YES;
}

#pragma mark - Data Definition

- (GYDatabaseInfo *)databaseInfoForClass:(Class<GYModelObjectProtocol>)modelClass {
    GYDatabaseInfo *databaseInfo = [self databaseInfoForDbName:[modelClass dbName]];
    NSString *tableName = [modelClass tableName];
    if (!tableName.length) {
        NSLog(@"DB Error: Class %@ returned no table name.", NSStringFromClass(modelClass));
        NSAssert(NO, @"Table name cannot be nil.");
        // Returning nil makes every caller's inDatabase: a no-op instead of
        // running SQL built from an unusable identifier.
        return nil;
    }

    @synchronized(databaseInfo.updatedTables) {
        if (![databaseInfo.updatedTables containsObject:tableName]) {
            // Table and column names are interpolated into SQL; reject anything
            // that could change the statement instead of binding it.
            if (![self canUseSchemaIdentifiersForClass:modelClass]) {
                // Remember the failure so schema work and the log happen once,
                // and return nil so callers do not run SQL with it either.
                [databaseInfo.updatedTables addObject:tableName];
                return nil;
            }
            if ([self isTable:tableName existsWithDatabaseQueue:databaseInfo.databaseQueue]) {
                [self updateTableSchemaForClass:modelClass databaseQueue:databaseInfo.databaseQueue];
                [self updateIndicesForClass:modelClass databaseQueue:databaseInfo.databaseQueue];
            } else {
                [self createTableForClass:modelClass databaseQueue:databaseInfo.databaseQueue];
                [self createIndicesForClass:modelClass databaseQueue:databaseInfo.databaseQueue];
            }
            [databaseInfo.updatedTables addObject:tableName];
        }
    }

    return databaseInfo;
}

- (BOOL)canUseSchemaIdentifiersForClass:(Class<GYModelObjectProtocol>)modelClass {
    NSString *tableName = [modelClass tableName];
    if (![self isValidSQLIdentifier:tableName]) {
        NSLog(@"DB Error: Invalid table name '%@' for class %@. Only letters, digits and underscores are allowed.",
              tableName, NSStringFromClass(modelClass));
        NSAssert(NO, @"Invalid table name '%@' of class %@", tableName, NSStringFromClass(modelClass));
        return NO;
    }
    for (NSString *column in [GYDCUtilities allColumnsForClass:modelClass]) {
        if (![self isValidSQLIdentifier:column]) {
            NSLog(@"DB Error: Invalid column name '%@' for class %@ (table '%@'). Only letters, digits and underscores are allowed.",
                  column, NSStringFromClass(modelClass), tableName);
            NSAssert(NO, @"Invalid column name '%@' of class %@", column, NSStringFromClass(modelClass));
            return NO;
        }
    }
    return YES;
}

- (BOOL)isValidSQLIdentifier:(NSString *)identifier {
    if (!identifier.length) {
        return NO;
    }
    // A bare SQLite identifier cannot start with a digit.
    unichar firstCharacter = [identifier characterAtIndex:0];
    if (firstCharacter >= '0' && firstCharacter <= '9') {
        return NO;
    }
    static NSCharacterSet *invalidCharacters;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        invalidCharacters = [[NSCharacterSet characterSetWithCharactersInString:
                              @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"] invertedSet];
    });
    return [identifier rangeOfCharacterFromSet:invalidCharacters].location == NSNotFound;
}

- (BOOL)isTable:(NSString *)tableName existsWithDatabaseQueue:(FMDatabaseQueue *)databaseQueue {
    __block BOOL result = NO;
    NSString *sql = @"SELECT tbl_name FROM sqlite_master WHERE type='table' AND tbl_name=?";
    [databaseQueue inDatabase:^(FMDatabase *db) {
        FMResultSet *resultSet = [db executeQuery:sql withArgumentsInArray:@[ tableName ]];
        if ([resultSet next]) {
            result = YES;
        }
        [resultSet close];
    }];
    return result;
}

- (void)updateTableSchemaForClass:(Class<GYModelObjectProtocol>)modelClass
                    databaseQueue:(FMDatabaseQueue *)databaseQueue {
    NSArray *existingColumns = [self columnsForTable:[modelClass tableName] databaseQueue:databaseQueue];
    NSArray *columns = [GYDCUtilities allColumnsForClass:modelClass];
    
    if ([self isVirtualTableForClass:modelClass]) {
        NSAssert([modelClass primaryKey] ? existingColumns.count == columns.count - 1 : existingColumns.count == columns.count,
                 @"Cannot ALTER virtual table.");
        return;
    }
    
    NSMutableArray *unmappedColumns = [[NSMutableArray alloc] init];
    for (NSString *existingColumn in existingColumns) {
        if (![columns containsObject:existingColumn]) {
            [unmappedColumns addObject:existingColumn];
        }
    }
    if (unmappedColumns.count) {
        // Removing a persistent property is not supported; the column stays in
        // the table. Queries select explicit columns, so the leftover column is
        // ignored instead of shifting the column-to-property mapping.
        NSLog(@"DB Warning: Column(s) %@ in table '%@' do not map to any property and will be ignored. Removing properties is not supported by migration.",
              [unmappedColumns componentsJoinedByString:@", "],
              [modelClass tableName]);
        NSAssert(NO, @"DB Error: No mapping for existing column(s) %@ in table '%@'",
                 [unmappedColumns componentsJoinedByString:@", "],
                 [modelClass tableName]);
    }
    
    // Compare column sets, not counts: removing one property and adding another
    // keeps the count equal, but the new column still has to be created.
    for (NSString *column in columns) {
        if (![existingColumns containsObject:column]) {
            NSString *property = [GYDCUtilities propertyForClass:modelClass column:column];
            NSString *sql = [NSString stringWithFormat:@"ALTER TABLE %@ ADD COLUMN %@",
                             [modelClass tableName],
                             [self columnDefinitionForClass:modelClass property:property]];
            [databaseQueue inDatabase:^(FMDatabase *db) {
                BOOL success = [self executeUpdate:sql
                               withArgumentsInArray:nil
                                        inDatabase:db
                                           context:[NSString stringWithFormat:@"Add column '%@' to table '%@'", column, [modelClass tableName]]];
                if (success) {
                    NSLog(@"DB Log: Add column '%@' for table '%@'.", column, [modelClass tableName]);
                }
            }];
        }
    }
}

- (NSArray *)columnsForTable:(NSString *)tableName databaseQueue:(FMDatabaseQueue *)databaseQueue {
    NSMutableArray *columns = [[NSMutableArray alloc] init];
    [databaseQueue inDatabase:^(FMDatabase *db) {
        FMResultSet *resultSet = [db executeQuery:[NSString stringWithFormat:@"PRAGMA table_info(%@)", tableName]];
        while ([resultSet next]) {
            [columns addObject:[resultSet stringForColumn:@"name"]];
        }
    }];
    return columns;
}

- (void)updateIndicesForClass:(Class<GYModelObjectProtocol>)modelClass
                databaseQueue:(FMDatabaseQueue *)databaseQueue {
    if (![(Class)modelClass respondsToSelector:@selector(indices)])
        return;
    
    NSMutableSet *existingIndices = [self indicesForTable:[modelClass tableName] databaseQueue:databaseQueue];
    
    for (NSArray *index in [modelClass indices]) {
        NSString *indexName = [self indexNameForTable:[modelClass tableName] properties:index];
        if (![existingIndices containsObject:indexName]) {
            [self createIndexForClass:modelClass Properties:index databaseQueue:databaseQueue];
        } else {
            [existingIndices removeObject:indexName];
        }
    }
    
    // Only drop indices created by GYDataCenter, which names them
    // "<tableName>_<property>_...". An index created by the host app (or by a
    // migration script) on this table must not be removed behind its back.
    NSString *ownedIndexPrefix = [NSString stringWithFormat:@"%@_", [modelClass tableName]];
    for (NSString *indexName in existingIndices) {
        if ([indexName hasPrefix:ownedIndexPrefix]) {
            NSLog(@"DB Log: Dropping index '%@' of table '%@' because it is no longer declared by the model.",
                  indexName, [modelClass tableName]);
            [self dropIndex:indexName databaseQueue:databaseQueue];
        } else {
            NSLog(@"DB Warning: Index '%@' on table '%@' was not created by GYDataCenter and is left untouched.",
                  indexName, [modelClass tableName]);
        }
    }
}

- (NSMutableSet *)indicesForTable:(NSString *)tableName databaseQueue:(FMDatabaseQueue *)databaseQueue {
    NSMutableSet *indices = [[NSMutableSet alloc] init];
    NSString *sql = [[NSString alloc] initWithFormat:@"PRAGMA index_list(%@)", tableName];
    [databaseQueue inDatabase:^(FMDatabase *db) {
        FMResultSet *resultSet = [db executeQuery:sql];
        while ([resultSet next]) {
            NSString *indexName = [resultSet stringForColumn:@"name"];
            if (![indexName hasPrefix:@"sqlite_autoindex_"]) {
                [indices addObject:[resultSet stringForColumn:@"name"]];
            }
        }
    }];
    return indices;
}

- (void)dropIndex:(NSString *)indexName databaseQueue:(FMDatabaseQueue *)databaseQueue {
    [databaseQueue inDatabase:^(FMDatabase *db) {
        NSString *sql = [[NSString alloc] initWithFormat:@"DROP INDEX %@", indexName];
        [self executeUpdate:sql
        withArgumentsInArray:nil
                 inDatabase:db
                    context:[NSString stringWithFormat:@"Drop index '%@'", indexName]];
    }];
}

- (void)createTableForClass:(Class<GYModelObjectProtocol>)modelClass
              databaseQueue:(FMDatabaseQueue *)databaseQueue {
    NSString *sql;
    if ([self isVirtualTableForClass:modelClass]) {
        sql = [self sqlForCreateVirtualTableForClass:modelClass];
    } else {
        sql = [self sqlForCreateTableForClass:modelClass];
    }
    
    [databaseQueue inDatabase:^(FMDatabase *db) {
        BOOL success = [self executeUpdate:sql
                       withArgumentsInArray:nil
                                inDatabase:db
                                   context:[NSString stringWithFormat:@"Create table '%@'", [modelClass tableName]]];
        if (success) {
            NSLog(@"DB Log: Create table '%@' for database %@.",
                  [modelClass tableName],
                  [modelClass dbName]);
        }
    }];
}

- (NSString *)sqlForCreateVirtualTableForClass:(Class<GYModelObjectProtocol>)modelClass {
    NSMutableArray *columns = [[GYDCUtilities allColumnsForClass:modelClass] mutableCopy];
    [columns removeObject:[GYDCUtilities columnForClass:modelClass property:[modelClass primaryKey]]];
    if ([(Class)modelClass respondsToSelector:@selector(tokenize)]) {
        NSString *tokenize = [modelClass tokenize];
        if (tokenize.length) {
            [columns addObject:[NSString stringWithFormat:@"tokenize=%@", tokenize]];
        }
    }
    
    return [NSString stringWithFormat:@"CREATE VIRTUAL TABLE %@ USING %@(%@)",
            [modelClass tableName],
            [modelClass fts],
            [columns componentsJoinedByString:@","]];
}

- (NSString *)sqlForCreateTableForClass:(Class<GYModelObjectProtocol>)modelClass {
    NSArray *columnDefinitions = [self columnDefinitionsForClass:modelClass];
    return [NSString stringWithFormat:@"CREATE TABLE IF NOT EXISTS %@ (%@)",
            [modelClass tableName],
            [columnDefinitions componentsJoinedByString:@","]];
}

- (NSArray *)columnDefinitionsForClass:(Class<GYModelObjectProtocol>)modelClass {
    NSMutableArray *columnDefinitions = [[NSMutableArray alloc] init];
    for (NSString *property in [self sortedPropertiesForClass:modelClass]) {
        [columnDefinitions addObject:[self columnDefinitionForClass:modelClass property:property]];
    }
    return columnDefinitions;
}

- (NSArray *)sortedPropertiesForClass:(Class<GYModelObjectProtocol>)modelClass {
    NSString *primaryKey = [modelClass primaryKey];
    NSMutableArray *properties = [[GYDCUtilities persistentPropertiesForClass:modelClass] mutableCopy];
    if (primaryKey) {
        [properties removeObject:primaryKey];
    }
    [properties sortUsingComparator:^NSComparisonResult(NSString *obj1, NSString *obj2) {
        return [obj1 compare:obj2];
    }];
    if (primaryKey) {
        [properties insertObject:primaryKey atIndex:0];
    }
    return properties;
}

- (NSString *)columnDefinitionForClass:(Class<GYModelObjectProtocol>)modelClass property:(NSString *)property {
    NSString *column = [GYDCUtilities columnForClass:modelClass property:property];
    
    NSMutableString *definition = nil;
    GYPropertyType propertyType = [[[modelClass propertyTypes] objectForKey:property] unsignedIntegerValue];
    
    if (propertyType == GYPropertyTypeRelationship) {
        NSAssert(![property isEqualToString:[modelClass primaryKey]], @"");
        Class<GYModelObjectProtocol> propertyClass = [[modelClass propertyClasses] objectForKey:property];
        NSString *primaryKey = [propertyClass primaryKey];
        if (primaryKey) {
            propertyType = [[[propertyClass propertyTypes] objectForKey:primaryKey] unsignedIntegerValue];
        } else {
            propertyType = GYPropertyTypeInteger;
        }
    }
    
    if ([self mapsIntegerForType:propertyType]) {
        if ([property isEqualToString:[modelClass primaryKey]]) {
            definition = [NSMutableString stringWithFormat:@"%@ INTEGER PRIMARY KEY AUTOINCREMENT", column];
        } else {
            definition = [NSMutableString stringWithFormat:@"%@ INTEGER", column];
        }
    } else if ([self mapsRealForType:propertyType]) {
        if ([property isEqualToString:[modelClass primaryKey]]) {
            definition = [NSMutableString stringWithFormat:@"%@ REAL PRIMARY KEY", column];
        } else {
            definition = [NSMutableString stringWithFormat:@"%@ REAL", column];
        }
    } else if ([self mapsTextForType:propertyType]) {
        if ([property isEqualToString:[modelClass primaryKey]]) {
            definition = [NSMutableString stringWithFormat:@"%@ TEXT PRIMARY KEY", column];
        } else {
            definition = [NSMutableString stringWithFormat:@"%@ TEXT", column];
        }
    } else {
        if ([property isEqualToString:[modelClass primaryKey]]) {
            // In SQLite, any column can be set as primary key regardless of its type.
            // However, supporting it for BLOB type incurs complexity and
            // I believe most of us, if not all, will never need such a feature.
            NSAssert(0, @"DB Error: Property '%@' could not be used as primary key.", property);
        } else {
            definition = [NSMutableString stringWithFormat:@"%@ BLOB", column];
        }
    }
    
    if ([(Class)modelClass respondsToSelector:@selector(defaultValues)]) {
        NSDictionary *defaultValues = [modelClass defaultValues];
        id defaultValue = [defaultValues objectForKey:property];
        if (defaultValue) {
            if ([property isEqualToString:[modelClass primaryKey]]) {
                // AUTOINCREMENT / rowid columns take their value from SQLite.
                NSLog(@"DB Warning: Ignoring the default value of primary key '%@' of class %@.",
                      property, NSStringFromClass(modelClass));
            } else if (defaultValue == [NSNull null]) {
                // SQL NULL is already the implicit default.
            } else if ([defaultValue isKindOfClass:[NSString class]]) {
                // A literal apostrophe would terminate the SQL string and turn
                // the rest of the default value into SQL.
                NSString *escapedDefaultValue = [(NSString *)defaultValue stringByReplacingOccurrencesOfString:@"'" withString:@"''"];
                [definition appendFormat:@" DEFAULT '%@'", escapedDefaultValue];
            } else if ([defaultValue isKindOfClass:[NSNumber class]]) {
                [definition appendFormat:@" DEFAULT %@", defaultValue];
            } else {
                NSLog(@"DB Warning: Ignoring the default value of property '%@' of class %@: only NSNumber, NSString and NSNull are supported, got %@.",
                      property, NSStringFromClass(modelClass), NSStringFromClass([defaultValue class]));
            }
        }
    }
    
    return definition;
}

- (void)createIndicesForClass:(Class<GYModelObjectProtocol>)modelClass
                databaseQueue:(FMDatabaseQueue *)databaseQueue {
    if (![(Class)modelClass respondsToSelector:@selector(indices)])
        return;
    
    if ([self isVirtualTableForClass:modelClass]) {
        NSAssert([modelClass indices].count == 0, @"Cannot create indices for virtual table.");
        return;
    }
    
    NSArray *indices = [modelClass indices];
    for (NSArray *index in indices) {
        [self createIndexForClass:modelClass Properties:index databaseQueue:databaseQueue];
    }
}

- (void)createIndexForClass:(Class<GYModelObjectProtocol>)modelClass
                 Properties:(NSArray *)properties
              databaseQueue:(FMDatabaseQueue *)databaseQueue {
    // Index names and columns are interpolated into SQL; validate them like
    // table and column names.
    for (id property in properties) {
        if (![property isKindOfClass:[NSString class]] || ![self isValidSQLIdentifier:property]) {
            NSLog(@"DB Error: Invalid index property '%@' of class %@.", property, NSStringFromClass(modelClass));
            NSAssert(NO, @"Invalid index property '%@' of class %@", property, NSStringFromClass(modelClass));
            return;
        }
    }
    [databaseQueue inDatabase:^(FMDatabase *db) {
        NSMutableString *columns = [[NSMutableString alloc] init];
        for (NSUInteger i = 0; i < [properties count]; ++i) {
            NSString *column = [GYDCUtilities columnForClass:modelClass property:[properties objectAtIndex:i]];
            if (!column || ![self isValidSQLIdentifier:column]) {
                NSLog(@"DB Error: Invalid index column '%@' of class %@.", column, NSStringFromClass(modelClass));
                NSAssert(NO, @"Invalid index column '%@' of class %@", column, NSStringFromClass(modelClass));
                return;
            }
            if (i) {
                [columns appendFormat:@",%@", column];
            } else {
                [columns appendString:column];
            }
        }
        NSString *sql = [[NSString alloc] initWithFormat:@"CREATE INDEX IF NOT EXISTS %@ ON %@ (%@)", [self indexNameForTable:[modelClass tableName] properties:properties], [modelClass tableName], columns];
        [self executeUpdate:sql
        withArgumentsInArray:nil
                 inDatabase:db
                    context:[NSString stringWithFormat:@"Create index '%@'", [self indexNameForTable:[modelClass tableName] properties:properties]]];
    }];
}

- (BOOL)isVirtualTableForClass:(Class<GYModelObjectProtocol>)modelClass {
    if ([modelClass fts].length) {
        return YES;
    } else {
        return NO;
    }
}

- (NSString *)indexNameForTable:(NSString *)tableName properties:(NSArray *)properties {
    return [[NSString alloc] initWithFormat:@"%@_%@", tableName, [properties componentsJoinedByString:@"_"]];
}

- (BOOL)mapsIntegerForType:(GYPropertyType)type {
    switch (type) {
        case GYPropertyTypeInteger:
        case GYPropertyTypeBoolean:
            return YES;
            break;
        default:
            return NO;
            break;
    }
}

- (BOOL)mapsRealForType:(GYPropertyType)type {
    switch (type) {
        case GYPropertyTypeFloat:
        case GYPropertyTypeDate:
            return YES;
            break;
        default:
            return NO;
            break;
    }
}

- (BOOL)mapsTextForType:(GYPropertyType)type {
    switch (type) {
        case GYPropertyTypeString:
            return YES;
            break;
        default:
            return NO;
            break;
    }
}

#pragma mark - Utilities

- (GYDatabaseInfo *)databaseInfoForDbName:(NSString *)dbName {
    GYDatabaseInfo *databaseInfo = nil;
    BOOL needsStatementCacheSetup = NO;
    @synchronized(_databaseInfos) {
        databaseInfo = [_databaseInfos objectForKey:dbName];
        if (!databaseInfo) {
            databaseInfo = [[GYDatabaseInfo alloc] init];
            databaseInfo.dbName = dbName;
            databaseInfo.writeCount = [[self.writeCounts objectForKey:dbName] integerValue];
            databaseInfo.databaseQueue = [FMDatabaseQueue databaseQueueWithPath:[self pathForDbName:dbName]];
            databaseInfo.commitQueue = dispatch_queue_create([[NSString stringWithFormat:@"GYDataCenter.commit.%@", dbName] UTF8String], NULL);
            databaseInfo.needsStatementCacheSetup = YES;
            [_databaseInfos setObject:databaseInfo forKey:dbName];
        }
        if (kAutoTransaction && !databaseInfo.timer) {
            [self autoTransactionForDatabaseInfo:databaseInfo];
        }
        needsStatementCacheSetup = databaseInfo.needsStatementCacheSetup;
        databaseInfo.needsStatementCacheSetup = NO;
    }
    if (needsStatementCacheSetup) {
        // Outside the lock: inDatabase: may wait for the database queue.
        [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
            [db setShouldCacheStatements:YES];
        }];
    }
    return databaseInfo;
}

- (NSString *)pathForDbName:(NSString *)dbName {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *documentsDirectory = [paths firstObject];
    return [documentsDirectory stringByAppendingPathComponent:[dbName stringByAppendingPathExtension:@"db"]];
}

- (void)autoTransactionForDatabaseInfo:(GYDatabaseInfo *)databaseInfo {
    databaseInfo.timerSuspended = NO;
    databaseInfo.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, databaseInfo.commitQueue);
    if (databaseInfo.timer) {
        [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
            [db beginTransaction];
        }];
        dispatch_source_set_timer(databaseInfo.timer,
                                  dispatch_time(DISPATCH_TIME_NOW, kTransactionTimeInterval * NSEC_PER_SEC),
                                  kTransactionTimeInterval * NSEC_PER_SEC,
                                  NSEC_PER_MSEC);
        dispatch_source_set_event_handler(databaseInfo.timer, ^{
            // The decision and the commit both happen inside the database queue,
            // so they are serialized with begin/commitTransactionForDbName:.
            [databaseInfo.databaseQueue inDatabase:^(FMDatabase *db) {
                if (databaseInfo.inExplicitTransaction || !databaseInfo.needCommitTransaction) {
                    return;
                }
                [db commit];
                [db beginTransaction];
                databaseInfo.needCommitTransaction = NO;
            }];
        });
        dispatch_resume(databaseInfo.timer);
    }
}

+ (NSString *)pathForAnalyzeStatistics {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *documentsDirectory = [paths firstObject];
    return [documentsDirectory stringByAppendingPathComponent:@"GYDataCenterAnalyzeStatistics"];
}

@end
