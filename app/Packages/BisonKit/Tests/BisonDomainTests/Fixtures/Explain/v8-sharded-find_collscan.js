{
  queryPlanner: {
    winningPlan: {
      stage: "SINGLE_SHARD",
      shards: [
        {
          explainVersion: "1",
          shardName: "replSet-89a889c8-deed-4875-9845-fb53101f4d6b",
          connectionString: "replSet-89a889c8-deed-4875-9845-fb53101f4d6b/127.0.0.1:56449,127.0.0.1:56451,127.0.0.1:56457",
          serverInfo: {
            host: "localhost",
            port: 0,
            version: "8.0.32",
            gitVersion: "f9eb55a7cc900f33a722a5b32a0fdbf54385c749"
          },
          namespace: "test_B260D0A1873749458F00.orders",
          parsedQuery: {
            createdAt: {
              $gt: ISODate("1970-01-01T00:16:30.000Z")
            }
          },
          indexFilterSet: false,
          queryHash: "3547EB0A",
          planCacheShapeHash: "3547EB0A",
          planCacheKey: "0CA2BE0B",
          optimizationTimeMillis: 0,
          maxIndexedOrSolutionsReached: false,
          maxIndexedAndSolutionsReached: false,
          maxScansToExplodeReached: false,
          prunedSimilarIndexes: false,
          winningPlan: {
            isCached: false,
            stage: "COLLSCAN",
            filter: {
              createdAt: {
                $gt: ISODate("1970-01-01T00:16:30.000Z")
              }
            },
            direction: "forward"
          },
          rejectedPlans: []
        }
      ]
    }
  },
  executionStats: {
    nReturned: 9,
    executionTimeMillis: 0,
    totalKeysExamined: 0,
    totalDocsExamined: 1000,
    executionStages: {
      stage: "SINGLE_SHARD",
      nReturned: 9,
      executionTimeMillis: 0,
      totalKeysExamined: 0,
      totalDocsExamined: 1000,
      totalChildMillis: NumberLong("0"),
      shards: [
        {
          shardName: "replSet-89a889c8-deed-4875-9845-fb53101f4d6b",
          executionSuccess: true,
          nReturned: 9,
          executionTimeMillis: 0,
          totalKeysExamined: 0,
          totalDocsExamined: 1000,
          executionStages: {
            isCached: false,
            stage: "COLLSCAN",
            filter: {
              createdAt: {
                $gt: ISODate("1970-01-01T00:16:30.000Z")
              }
            },
            nReturned: 9,
            executionTimeMillisEstimate: 0,
            works: 1001,
            advanced: 9,
            needTime: 991,
            needYield: 0,
            saveState: 0,
            restoreState: 0,
            isEOF: 1,
            direction: "forward",
            docsExamined: 1000
          }
        }
      ]
    }
  },
  queryShapeHash: "38EEBEDCCC9CAD46B611D1129479BA089420E8D29462D600B0DF70E778BA4D3F",
  serverInfo: {
    host: "localhost",
    port: 32747,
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
  command: {
    find: "orders",
    filter: {
      createdAt: {
        $gt: ISODate("1970-01-01T00:16:30.000Z")
      }
    },
    maxTimeMS: 60000,
    comment: "bison:explain:0e436fd5-a086-40b4-80e7-1a74b397ef86",
    $db: "test_B260D0A1873749458F00",
    lsid: {
      id: UUID("f663875a-8737-4a27-b291-7991053b83e3")
    },
    $clusterTime: {
      clusterTime: Timestamp({ t: 1790618068, i: 35 }),
      signature: {
        hash: BinData(0, "AAAAAAAAAAAAAAAAAAAAAAAAAAA="),
        keyId: NumberLong("0")
      }
    }
  },
  ok: Double(1),
  $clusterTime: {
    clusterTime: Timestamp({ t: 1790618068, i: 35 }),
    signature: {
      hash: BinData(0, "AAAAAAAAAAAAAAAAAAAAAAAAAAA="),
      keyId: NumberLong("0")
    }
  },
  operationTime: Timestamp({ t: 1790618068, i: 35 })
}