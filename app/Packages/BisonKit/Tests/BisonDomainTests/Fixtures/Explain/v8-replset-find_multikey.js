{
  explainVersion: "1",
  queryPlanner: {
    namespace: "test_249B498365534BDFBEC6.orders",
    parsedQuery: {
      tags: {
        $eq: "a"
      }
    },
    indexFilterSet: false,
    queryHash: "6D042180",
    planCacheShapeHash: "6D042180",
    planCacheKey: "EFC7AA33",
    optimizationTimeMillis: 0,
    maxIndexedOrSolutionsReached: false,
    maxIndexedAndSolutionsReached: false,
    maxScansToExplodeReached: false,
    prunedSimilarIndexes: false,
    winningPlan: {
      isCached: false,
      stage: "LIMIT",
      limitAmount: 3,
      inputStage: {
        stage: "FETCH",
        inputStage: {
          stage: "IXSCAN",
          keyPattern: {
            tags: 1
          },
          indexName: "tags_1",
          isMultiKey: true,
          multiKeyPaths: {
            tags: [
              "tags"
            ]
          },
          isUnique: false,
          isSparse: false,
          isPartial: false,
          indexVersion: 2,
          direction: "forward",
          indexBounds: {
            tags: [
              "[\"a\", \"a\"]"
            ]
          }
        }
      }
    },
    rejectedPlans: []
  },
  executionStats: {
    executionSuccess: true,
    nReturned: 3,
    executionTimeMillis: 0,
    totalKeysExamined: 3,
    totalDocsExamined: 3,
    executionStages: {
      isCached: false,
      stage: "LIMIT",
      nReturned: 3,
      executionTimeMillisEstimate: 0,
      works: 4,
      advanced: 3,
      needTime: 0,
      needYield: 0,
      saveState: 0,
      restoreState: 0,
      isEOF: 1,
      limitAmount: 3,
      inputStage: {
        stage: "FETCH",
        nReturned: 3,
        executionTimeMillisEstimate: 0,
        works: 3,
        advanced: 3,
        needTime: 0,
        needYield: 0,
        saveState: 0,
        restoreState: 0,
        isEOF: 0,
        docsExamined: 3,
        alreadyHasObj: 0,
        inputStage: {
          stage: "IXSCAN",
          nReturned: 3,
          executionTimeMillisEstimate: 0,
          works: 3,
          advanced: 3,
          needTime: 0,
          needYield: 0,
          saveState: 0,
          restoreState: 0,
          isEOF: 0,
          keyPattern: {
            tags: 1
          },
          indexName: "tags_1",
          isMultiKey: true,
          multiKeyPaths: {
            tags: [
              "tags"
            ]
          },
          isUnique: false,
          isSparse: false,
          isPartial: false,
          indexVersion: 2,
          direction: "forward",
          indexBounds: {
            tags: [
              "[\"a\", \"a\"]"
            ]
          },
          keysExamined: 3,
          seeks: 1,
          dupsTested: 3,
          dupsDropped: 0
        }
      }
    }
  },
  queryShapeHash: "034215E38019924BE51F7007B70FC6DCC25F7C2E0F637CD70462EDA7942EC646",
  command: {
    find: "orders",
    filter: {
      tags: "a"
    },
    limit: NumberLong("3"),
    $db: "test_249B498365534BDFBEC6"
  },
  serverInfo: {
    host: "localhost",
    port: 0,
    version: "8.0.32",
    gitVersion: "f9eb55a7cc900f33a722a5b32a0fdbf54385c749"
  },
  serverParameters: {
    internalQueryFacetBufferSizeBytes: 104857600,
    internalQueryFacetMaxOutputDocSizeBytes: 104857600,
    internalLookupStageIntermediateDocumentMaxSizeBytes: 104857600,
    internalDocumentSourceGroupMaxMemoryBytes: 104857600,
    internalQueryMaxBlockingSortMemoryUsageBytes: 104857600,
    internalQueryProhibitBlockingMergeOnMongoS: 0,
    internalQueryMaxAddToSetBytes: 104857600,
    internalDocumentSourceSetWindowFieldsMaxMemoryBytes: 104857600,
    internalQueryFrameworkControl: "trySbeRestricted",
    internalQueryPlannerIgnoreIndexWithCollationForRegex: 1
  },
  ok: Double(1),
  $clusterTime: {
    clusterTime: Timestamp({ t: 1790618067, i: 24 }),
    signature: {
      hash: BinData(0, "AAAAAAAAAAAAAAAAAAAAAAAAAAA="),
      keyId: NumberLong("0")
    }
  },
  operationTime: Timestamp({ t: 1790618067, i: 24 })
}