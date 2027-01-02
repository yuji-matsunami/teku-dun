# teku_dun_api_client.model.LocationRequest

## Load the model package
```dart
import 'package:teku_dun_api_client/api.dart';
```

## Properties
Name | Type | Description | Notes
------------ | ------------- | ------------- | -------------
**recordedAt** | [**DateTime**](DateTime.md) | Device-recorded time in RFC 3339 format; requests more than five minutes in the future are refused with the code `future_time`. | 
**latitude** | **double** | Latitude in decimal degrees. | 
**longitude** | **double** | Longitude in decimal degrees. | 
**accuracyM** | **double** | Horizontal accuracy in metres. | 

[[Back to Model list]](../README.md#documentation-for-models) [[Back to API list]](../README.md#documentation-for-api-endpoints) [[Back to README]](../README.md)


