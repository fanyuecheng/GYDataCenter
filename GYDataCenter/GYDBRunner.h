//
//  GYDBRunner.h
//  GYDBRunner
//
//  Created by 佘泽坡 on 6/24/16.
//  Copyright © 2016 佘泽坡. All rights reserved.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, GYSQLJoinType) {
    GYSQLJoinTypeInner,
    GYSQLJoinTypeLeft,
    GYSQLJoinTypeCross
};

@protocol GYModelObjectProtocol;

/**
 * Cache callbacks. They run inside the database's serial queue, so an
 * implementation must not call back into GYDBRunner (for example to load
 * objects): FMDB does not allow re-entering the same queue and the call would
 * deadlock. GYDataContext implements these using an in-memory dictionary only.
 */
@protocol GYDBCache <NSObject>

- (id)objectOfClass:(Class<GYModelObjectProtocol>)modelClass id:(id)objectId;
- (void)cacheObject:(id<GYModelObjectProtocol>)modelObject;

@end

@interface GYDBRunner : NSObject

@property (nonatomic, weak) id<GYDBCache> cacheDelegate;

+ (GYDBRunner *)sharedInstanceWithCacheDelegate:(id<GYDBCache>)delegate;

/**
 *
 * @param modelClass Class of the model objects that you want to fetch.
 *
 * @param properties Properties you need. Pass nil to get values of all properties.
 *
 * @param where Where clause of SQL. Use '?'s as placeholders for arguments.
 *
 * @param arguments Values to bind to the where clause.
 *
 * @return Objects that match the condition of the where clause.
 *
 */

- (NSArray *)objectsOfClass:(Class<GYModelObjectProtocol>)modelClass
                 properties:(nullable NSArray *)properties
                      where:(NSString *)where
                  arguments:(NSArray *)arguments;

/** Join two tables.
 *
 * @param leftClass Class of the first join table.
 *
 * @param leftProperties Properties of leftClass that you need. Pass nil to get values of all properties.
 *
 * @param rightClass Class of the second join table.
 *
 * @param rightProperties Properties of rightClass that you need. Pass nil to get values of all properties.
 *
 * @param joinType GYSQLJoinTypeInner, GYSQLJoinTypeLeft or GYSQLJoinTypeCross.
 *
 * @param joinCondition Join condition. For example: 'leftTableName.property1 = rightTableName.property2'.
 *
 * @param where Where clause of SQL. Use '?'s as placeholders for arguments.
 *
 * @param arguments Values to bind to the where clause.
 *
 * @return @[ @[`Objects of left class`], @[`objects of right class`] ].
 *
 */

- (NSArray *)objectsOfClass:(Class<GYModelObjectProtocol>)leftClass
                 properties:(NSArray *)leftProperties
                 rightClass:(Class<GYModelObjectProtocol>)rightClass
                 properties:(NSArray *)rightProperties
                   joinType:(GYSQLJoinType)joinType
              joinCondition:(NSString *)joinCondition
                      where:(NSString *)where
                  arguments:(NSArray *)arguments;

/**
 *
 * @param modelClass Class of the model objects that you want to query.
 *
 * @param where Where clause of SQL. Use '?'s as placeholders for arguments.
 *
 * @param arguments Values to bind to the where clause.
 *
 * @return Primary key values that match the condition of the where clause.
 *
 */

- (NSArray *)idsOfClass:(Class<GYModelObjectProtocol>)modelClass
                  where:(NSString *)where
              arguments:(NSArray *)arguments;

/**
 *
 * @param modelClass Class of the model objects that you want to query.
 *
 * @param function Aggregate function. For example: 'count(*)', 'sum(value)'...
 *
 * @param where Where clause of SQL. Use '?'s as placeholders for arguments.
 *
 * @param arguments Values to bind to the where clause.
 *
 * @return Result of the aggregate function.
 *
 */

- (NSNumber *)aggregateOfClass:(Class<GYModelObjectProtocol>)modelClass
                      function:(NSString *)function
                         where:(NSString *)where
                     arguments:(NSArray *)arguments;

/**
 *
 * @param object The object to be saved.
 *
 * @return YES if the row was written; NO if the object was nil/fault or the
 *         write failed (the error is logged).
 *
 */

- (BOOL)saveObject:(id<GYModelObjectProtocol>)object;

/**
 *
 * @param modelClass Class of the model objects that you want to delete.
 *
 * @param where Where clause of SQL. Use '?'s as placeholders for arguments.
 *
 * @param arguments Values to bind to the where clause.
 *
 */

- (void)deleteClass:(Class<GYModelObjectProtocol>)modelClass
              where:(NSString *)where
          arguments:(NSArray *)arguments;

/**
 *
 * @param modelClass Class of the model objects that you want to update.
 *
 * @param set Property and new value pairs.
 *
 * @param where Where clause of SQL. Use '?'s as placeholders for arguments.
 *
 * @param arguments Values to bind to the where clause.
 *
 * @return The number of rows changed, or -1 if the update failed or the set
 *         contained nothing but the primary key (logged). Updating the primary
 *         key is not supported and is ignored.
 *
 */

- (NSInteger)updateClass:(Class<GYModelObjectProtocol>)modelClass
                     set:(NSDictionary *)set
                   where:(NSString *)where
               arguments:(NSArray *)arguments;

- (void)beginTransactionForDbName:(NSString *)dbName;

/**
 * @return YES if the transaction was rolled back instead of committed because
 *         a nested transaction had failed. Cache layers must be invalidated in
 *         that case, since the writes are gone from the database.
 */
- (BOOL)commitTransactionForDbName:(NSString *)dbName;

- (void)rollbackTransactionForDbName:(NSString *)dbName;

- (void)vacuumAllDBs;

/**
 * Flushes pending writes and closes the database.
 *
 * Call it while no other operation is using dbName. GYDataContext serializes it
 * with every other operation on the same database through the per-database
 * queue; calling the runner directly from multiple threads at once is not
 * supported.
 *
 * @return NO if the database was skipped because a transaction is open or it
 *         was used again during synchronization (the caller keeps running and
 *         should retry later).
 */
- (BOOL)synchronizeDB:(NSString *)dbName;

@end

NS_ASSUME_NONNULL_END
