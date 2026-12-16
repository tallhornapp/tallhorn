{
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
  splitPipeline: null,
  shards: {
    "replSet-89a889c8-deed-4875-9845-fb53101f4d6b": {
      host: "127.0.0.1:56449",
      explainVersion: "2",
      queryPlanner: {
        namespace: "test_B260D0A1873749458F00.orders",
        parsedQuery: {
          status: {
            $eq: "paid"
          }
        },
        indexFilterSet: false,
        queryHash: "469E49BC",
        planCacheShapeHash: "469E49BC",
        planCacheKey: "6869D0AC",
        optimizationTimeMillis: 0,
        optimizedPipeline: true,
        maxIndexedOrSolutionsReached: false,
        maxIndexedAndSolutionsReached: false,
        maxScansToExplodeReached: false,
        prunedSimilarIndexes: false,
        winningPlan: {
          isCached: false,
          queryPlan: {
            stage: "GROUP",
            planNodeId: 3,
            inputStage: {
              stage: "PROJECTION_COVERED",
              planNodeId: 2,
              transformBy: {
                status: true,
                _id: false
              },
              inputStage: {
                stage: "IXSCAN",
                planNodeId: 1,
                keyPattern: {
                  status: 1,
                  createdAt: -1
                },
                indexName: "status_1_createdAt_-1",
                isMultiKey: false,
                multiKeyPaths: {
                  status: [],
                  createdAt: []
                },
                isUnique: false,
                isSparse: false,
                isPartial: false,
                indexVersion: 2,
                direction: "forward",
                indexBounds: {
                  status: [
                    "[\"paid\", \"paid\"]"
                  ],
                  createdAt: [
                    "[MaxKey, MinKey]"
                  ]
                }
              }
            }
          },
          slotBasedPlan: {
            slots: "$$RESULT=s7 env: {  }",
            stages: "[3] project [s7 = newBsonObj(\"_id\", s4, \"c\", s6)] \n[3] project [s6 = (convert ( s5, int32) ?: s5)] \n[3] group [s4] [s5 = count()] spillSlots[s3] mergingExprs[sum(s3)] \n[3] project [s4 = (s1 ?: null)] \n[1] ixseek KS(3C70616964000F0104) KS(3C7061696400F5FE04) none s2 none none [s1 = 0] @\"4bc89701-06e6-45b6-8bdc-d87bfe105369\" @\"status_1_createdAt_-1\" true "
          }
        },
        rejectedPlans: []
      },
      executionStats: {
        executionSuccess: true,
        nReturned: 1,
        executionTimeMillis: 0,
        totalKeysExamined: 334,
        totalDocsExamined: 0,
        executionStages: {
          stage: "project",
          planNodeId: 3,
          nReturned: 1,
          executionTimeMillisEstimate: 0,
          opens: 1,
          closes: 1,
          saveState: 0,
          restoreState: 0,
          isEOF: 1,
          projections: {
            "7": "newBsonObj(\"_id\", s4, \"c\", s6) "
          },
          inputStage: {
            stage: "project",
            planNodeId: 3,
            nReturned: 1,
            executionTimeMillisEstimate: 0,
            opens: 1,
            closes: 1,
            saveState: 0,
            restoreState: 0,
            isEOF: 1,
            projections: {
              "6": "(convert ( s5, int32) ?: s5) "
            },
            inputStage: {
              stage: "group",
              planNodeId: 3,
              nReturned: 1,
              executionTimeMillisEstimate: 0,
              opens: 1,
              closes: 1,
              saveState: 0,
              restoreState: 0,
              isEOF: 1,
              groupBySlots: [
                NumberLong("4")
              ],
              expressions: {
                "5": "count() ",
                initExprs: {
                  "5": null
                }
              },
              mergingExprs: {
                "3": "sum(s3) "
              },
              usedDisk: false,
              spills: 0,
              spilledBytes: 0,
              spilledRecords: 0,
              spilledDataStorageSize: 0,
              inputStage: {
                stage: "project",
                planNodeId: 3,
                nReturned: 334,
                executionTimeMillisEstimate: 0,
                opens: 1,
                closes: 1,
                saveState: 0,
                restoreState: 0,
                isEOF: 1,
                projections: {
                  "4": "(s1 ?: null) "
                },
                inputStage: {
                  stage: "ixseek",
                  planNodeId: 1,
                  nReturned: 334,
                  executionTimeMillisEstimate: 0,
                  opens: 1,
                  closes: 1,
                  saveState: 0,
                  restoreState: 0,
                  isEOF: 1,
                  indexName: "status_1_createdAt_-1",
                  keysExamined: 334,
                  seeks: 1,
                  numReads: 335,
                  recordIdSlot: 2,
                  outputSlots: [
                    NumberLong("1")
                  ],
                  indexKeysToInclude: "00000000000000000000000000000001",
                  seekKeyLow: "KS(3C70616964000F0104) ",
                  seekKeyHigh: "KS(3C7061696400F5FE04) "
                }
              }
            }
          }
        }
      }
    }
  },
  queryShapeHash: "49A3EF407FE0F6DDEAD6A389492ED54B357EB042913E66B4293790F61A6606B6",
  command: {
    aggregate: "orders",
    pipeline: [
      {
        $match: {
          status: "paid"
        }
      },
      {
        $group: {
          _id: "$status",
          c: {
            $sum: 1
          }
        }
      }
    ],
    cursor: {},
    allowDiskUse: false,
    maxTimeMS: NumberLong("60000")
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